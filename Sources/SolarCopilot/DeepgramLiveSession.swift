import Foundation

/// Потоковое распознавание звонка через Deepgram WebSocket `/v1/listen` с разметкой
/// говорящих. Звук идёт в Deepgram непрерывно (номера говорящих сквозные на весь звонок),
/// а результат раскладывается по тем же 20-секундным кускам, что и раньше:
/// - пока кусок не закрыт, каждая готовая фраза сразу попадает в живой транскрипт (onPartial);
/// - когда Deepgram обработал звук до конца куска — кусок закрыт (onCommit, уходит в подсказки);
/// - если связь упала / Deepgram не успел за 12 с / кусок записан без связи — кусок целиком
///   уходит в запасной путь (onFallback → очередь whisper), как было до Deepgram.
/// Все поля трогаются только на очереди `q`.
final class DeepgramLiveSession: NSObject, URLSessionWebSocketDelegate {
    private struct PendingChunk {
        let seq: Int
        let wav: Data
        let start: Int      // сэмпл от начала записи
        let end: Int
        let registeredAt: Date
        let silent: Bool    // в куске нет речи по уровню звука — ждать Deepgram незачем
        var finalizeSent = false
    }
    private enum State { case idle, connecting, up, down }

    private let apiKey: String
    private let language: String
    private let sr = 16000.0
    private let commitTimeout: TimeInterval
    private let finalizeAfter: TimeInterval = 4
    private let q = DispatchQueue(label: "com.solar.copilot.deepgram")
    private var urlSession: URLSession?
    private var task: URLSessionWebSocketTask?
    private var connId = 0
    private var encoder: OggOpusEncoder?   // сжатие потока (nil = сырой PCM)
    private let useOpus: Bool
    private var state: State = .idle
    private var everUp = false
    private var announcedDown = false

    private var samplesFed = 0
    private var connBaseSample = 0
    private var taintedBefore = 0           // куски, начавшиеся раньше, Deepgram целиком не слышал
    private var processedUntil: Double = 0  // сек от начала записи, до куда Deepgram выдал финал
    private var words: [Int: [DeepgramWord]] = [:]
    private var ranges: [(seq: Int, start: Int, end: Int)] = []
    private var lastRegisteredEnd = 0
    private var lastSeq = 0
    private var pending: [PendingChunk] = []
    private var done: Set<Int> = []

    private var timer: DispatchSourceTimer?
    private var reconnectDelay: TimeInterval = 2
    private var reconnectScheduled = false
    private var lastSendAt = Date()
    private var lastMessageAt = Date()      // последнее сообщение от Deepgram (живость потока)
    private var finishing = false
    private var stopped = false
    private var finishCompletion: (() -> Void)?

    /// Колбэки вызываются на main.
    var onPartial: ((Int, String) -> Void)?
    var onCommit: ((Int, String) -> Void)?
    var onFallback: ((Int, Data) -> Void)?
    var onNotice: ((String) -> Void)?

    init(apiKey: String, language: String, commitTimeout: TimeInterval = 15) {
        self.apiKey = apiKey
        self.language = language
        self.commitTimeout = commitTimeout
        // Выключатель сжатия: `defaults write com.solar.copilot deepgramOpus -bool false`.
        self.useOpus = UserDefaults.standard.object(forKey: "deepgramOpus") as? Bool ?? true
        super.init()
    }

    // MARK: - Публичное API (потокобезопасно)

    func feed(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        q.async { [self] in
            guard !self.stopped, !self.finishing else { return }
            if self.state == .idle { self.connect() }
            if let t = self.task, self.state == .connecting || self.state == .up {
                let data = self.encoder?.encode(samples)
                    ?? samples.withUnsafeBufferPointer { Data(buffer: $0) }
                let id = self.connId
                guard !data.isEmpty else { self.samplesFed += samples.count; return }
                t.send(.data(data)) { [weak self] err in
                    guard let err = err else { return }
                    self?.q.async { self?.connectionLost(id, reason: "send: \(err.localizedDescription)") }
                }
                self.lastSendAt = Date()
            }
            self.samplesFed += samples.count
        }
    }

    func registerChunk(seq: Int, wav: Data, start: Int, end: Int, silent: Bool = false) {
        q.async {
            self.ranges.append((seq, start, end))
            self.lastRegisteredEnd = end
            self.lastSeq = seq
            self.pending.append(PendingChunk(seq: seq, wav: wav, start: start, end: end,
                                             registeredAt: Date(), silent: silent))
            self.evaluate()
        }
    }

    /// Дождаться финала (до 6 с), раздать оставшиеся куски и закрыть соединение.
    func finish(completion: @escaping () -> Void) {
        q.async {
            guard !self.stopped else { DispatchQueue.main.async(execute: completion); return }
            self.finishing = true
            self.finishCompletion = completion
            if let t = self.task, self.state == .connecting || self.state == .up {
                t.send(.string(#"{"type":"CloseStream"}"#)) { _ in }
                self.q.asyncAfter(deadline: .now() + 6) { self.completeFinish(reason: "timeout") }
            } else {
                self.completeFinish(reason: "no-connection")
            }
        }
    }

    /// Для стенда: имитация обрыва связи посреди звонка.
    func simulateConnectionDrop() {
        q.async { self.connectionLost(self.connId, reason: "simulated drop") }
    }

    // MARK: - Соединение

    private func connect() {
        connId += 1
        let id = connId
        connBaseSample = samplesFed
        taintedBefore = samplesFed
        processedUntil = Double(samplesFed) / sr
        state = .connecting
        lastMessageAt = Date()
        startTimerIfNeeded()
        // Новый Ogg-поток на каждое соединение (заголовки + отсчёт времени с нуля).
        encoder = useOpus ? OggOpusEncoder() : nil
        // Ogg Opus Deepgram распознаёт по заголовку контейнера; сырой PCM надо описать.
        let format: [URLQueryItem] = encoder != nil ? [] : [
            URLQueryItem(name: "encoding", value: "linear16"),
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "channels", value: "1"),
        ]
        guard let url = DeepgramSettings.listenURL(scheme: "wss", language: language, extra: format + [
            URLQueryItem(name: "interim_results", value: "false"),
        ]) else { connectionLost(id, reason: "bad url"); return }
        if urlSession == nil {
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 15
            urlSession = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        }
        var req = URLRequest(url: url)
        req.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 15
        let t = urlSession!.webSocketTask(with: req)
        task = t
        t.resume()
        receive(t, id)
        AudioRecorder.log("DG connect #\(id) at \(String(format: "%.1f", Double(samplesFed) / sr))s"
                          + (encoder != nil ? " (opus \(OggOpusEncoder.bitRate / 1000) kbps)" : " (pcm)"))
    }

    private func receive(_ t: URLSessionWebSocketTask, _ id: Int) {
        t.receive { [weak self] result in
            guard let self = self else { return }
            self.q.async {
                guard id == self.connId else { return }
                switch result {
                case .success(let msg):
                    if case .string(let s) = msg { self.handle(s) }
                    else if case .data(let d) = msg, let s = String(data: d, encoding: .utf8) { self.handle(s) }
                    if self.state == .connecting || self.state == .up { self.receive(t, id) }
                case .failure(let err):
                    self.connectionLost(id, reason: "receive: \(err.localizedDescription)")
                }
            }
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        q.async {
            guard webSocketTask === self.task, self.state == .connecting else { return }
            self.state = .up
            self.reconnectDelay = 2
            AudioRecorder.log("DG connected #\(self.connId)")
            if self.announcedDown {
                self.announcedDown = false
                self.notice("✅ Deepgram снова на связи — говорящие снова размечаются (нумерация могла начаться заново)")
            }
            self.everUp = true
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        q.async {
            guard webSocketTask === self.task else { return }
            let r = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            self.connectionLost(self.connId, reason: "closed code=\(closeCode.rawValue) \(r)")
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        q.async {
            guard task === self.task else { return }
            if let http = task.response as? HTTPURLResponse, http.statusCode >= 400 {
                self.connectionLost(self.connId, reason: "HTTP \(http.statusCode)")
            } else if let e = error {
                self.connectionLost(self.connId, reason: e.localizedDescription)
            }
        }
    }

    private func connectionLost(_ id: Int, reason: String) {
        guard id == connId, state == .connecting || state == .up else { return }
        state = .down
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        AudioRecorder.log("DG connection #\(id) lost: \(reason)")
        settlePending()
        if finishing { completeFinish(reason: "closed"); return }
        if !announcedDown {
            announcedDown = true
            notice("⚠️ Deepgram недоступен — распознаю локально (без разметки говорящих), звук пишется")
        }
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard !reconnectScheduled, !stopped else { return }
        reconnectScheduled = true
        let delay = reconnectDelay
        reconnectDelay = min(reconnectDelay * 2, 30)
        q.asyncAfter(deadline: .now() + delay) {
            self.reconnectScheduled = false
            guard !self.stopped, !self.finishing, self.state == .down else { return }
            self.connect()
        }
    }

    // MARK: - Результаты

    private func handle(_ text: String) {
        lastMessageAt = Date()
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let type = obj["type"] as? String ?? ""
        if type == "Error" || obj["err_code"] != nil {
            AudioRecorder.log("DG error message: \(obj["err_code"] ?? "") \(obj["description"] ?? obj["err_msg"] ?? "")")
            return
        }
        guard type == "Results", (obj["is_final"] as? Bool) == true else { return }
        let base = Double(connBaseSample) / sr
        let start = (obj["start"] as? Double) ?? 0
        let duration = (obj["duration"] as? Double) ?? 0
        processedUntil = max(processedUntil, base + start + duration)
        if ProcessInfo.processInfo.environment["DG_DEBUG"] != nil {
            AudioRecorder.log(String(format: "DG final start=%.2f dur=%.2f fin=%@ speech_final=%@ processed=%.2f fed=%.2f",
                base + start, duration, "\(obj["from_finalize"] ?? "-")", "\(obj["speech_final"] ?? "-")",
                processedUntil, Double(samplesFed) / sr))
        }
        let channel = obj["channel"] as? [String: Any]
        let alt = (channel?["alternatives"] as? [[String: Any]])?.first
        let ws = SpeakerFormat.parseWords(alt?["words"] as? [[String: Any]] ?? [], offset: base)
        var touched = Set<Int>()
        for w in ws {
            let seq = seqFor(time: w.start)
            guard !done.contains(seq) else { continue }
            words[seq, default: []].append(w)
            touched.insert(seq)
        }
        for seq in touched.sorted() {
            let rendered = SpeakerFormat.render(words[seq] ?? [])
            DispatchQueue.main.async { self.onPartial?(seq, rendered) }
        }
        evaluate()
    }

    private func seqFor(time: Double) -> Int {
        let s = Int(time * sr)
        if s >= lastRegisteredEnd { return lastSeq + 1 }
        for r in ranges.reversed() where s >= r.start { return r.seq }
        return ranges.first?.seq ?? 1
    }

    private func covered(_ c: PendingChunk) -> Bool {
        processedUntil * sr >= Double(c.end) - 0.15 * sr
    }

    private func evaluate() {
        let now = Date()
        var i = 0
        while i < pending.count {
            let c = pending[i]
            i += 1
            if done.contains(c.seq) { continue }
            let live = state == .connecting || state == .up
            if !live || c.start < taintedBefore { fallback(c, why: live ? "partial-coverage" : "offline"); continue }
            if covered(c) || (c.silent && words[c.seq] == nil) { commit(c); continue }
            if finishing { continue }
            let age = now.timeIntervalSince(c.registeredAt)
            if age > finalizeAfter && !c.finalizeSent, let t = task {
                pending[i - 1].finalizeSent = true
                t.send(.string(#"{"type":"Finalize"}"#)) { _ in }
                AudioRecorder.log("DG chunk=\(c.seq) finalize requested")
            }
            if age > commitTimeout {
                // Опоздавший кусок не держим: подсказкам нужен текст сейчас. Соединение
                // рвём, только если Deepgram совсем замолчал (иначе он просто тормозит).
                let silent = now.timeIntervalSince(lastMessageAt)
                AudioRecorder.log(String(format: "DG chunk=%d not finalized in %ds (processed=%.1fs, silent=%.1fs)",
                                         c.seq, Int(commitTimeout), processedUntil, silent))
                fallback(c, why: "timeout")
                if silent > 10 {
                    let id = connId
                    connectionLost(id, reason: "no messages \(Int(silent))s")
                    return
                }
            }
        }
        pending.removeAll { done.contains($0.seq) }
    }

    /// При обрыве: обработанное — закрыть Deepgram-текстом, остальное — в запасной путь.
    private func settlePending() {
        for c in pending where !done.contains(c.seq) {
            if c.start >= taintedBefore && covered(c) { commit(c) } else { fallback(c, why: "connection-lost") }
        }
        pending.removeAll()
    }

    private func commit(_ c: PendingChunk) {
        done.insert(c.seq)
        let text = SpeakerFormat.render(words.removeValue(forKey: c.seq) ?? [])
        let lag = Date().timeIntervalSince(c.registeredAt)
        AudioRecorder.log(String(format: "DG chunk=%d committed lines=%d lag=%.1fs", c.seq,
                                 text.isEmpty ? 0 : text.components(separatedBy: "\n").count, lag))
        DispatchQueue.main.async { self.onCommit?(c.seq, text) }
    }

    private func fallback(_ c: PendingChunk, why: String) {
        done.insert(c.seq)
        words.removeValue(forKey: c.seq)
        AudioRecorder.log("DG chunk=\(c.seq) → fallback (\(why))")
        let wav = c.wav
        DispatchQueue.main.async { self.onFallback?(c.seq, wav) }
    }

    private func completeFinish(reason: String) {
        guard !stopped else { return }
        stopped = true
        settlePending()
        timer?.cancel(); timer = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        state = .down
        urlSession?.invalidateAndCancel()
        urlSession = nil
        AudioRecorder.log("DG session finished (\(reason))")
        let done = finishCompletion
        finishCompletion = nil
        if let done = done { DispatchQueue.main.async(execute: done) }
    }

    // MARK: - Таймер: проверка кусков + keepalive

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self = self, !self.stopped else { return }
            self.evaluate()
            if self.state == .up, Date().timeIntervalSince(self.lastSendAt) > 4, let task = self.task {
                task.send(.string(#"{"type":"KeepAlive"}"#)) { _ in }
                self.lastSendAt = Date()
            }
        }
        timer = t
        t.resume()
    }

    private func notice(_ s: String) {
        DispatchQueue.main.async { self.onNotice?(s) }
    }
}
