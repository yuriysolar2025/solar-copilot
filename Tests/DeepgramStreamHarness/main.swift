import Foundation

/// Стенд Deepgram-потока: гоняет сырой PCM (16 кГц, mono, s16le) через DeepgramLiveSession
/// так же, как AudioRecorder (feed кадрами по 100 мс, куски по 20 с), с ускорением.
/// Режимы: normal | drop (обрыв связи на 45-й секунде) | offline (недоступный хост).
/// Запасной путь подменён фейковым whisper — видно, какие куски ушли в него.
enum AudioRecorder { static func log(_ s: String) { print("  log: " + s) } }

func wavData(_ samples: [Int16]) -> Data {
    var d = Data()
    func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
    func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
    d.append("RIFF".data(using: .ascii)!); u32(UInt32(36 + samples.count * 2))
    d.append("WAVEfmt ".data(using: .ascii)!); u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
    d.append("data".data(using: .ascii)!); u32(UInt32(samples.count * 2))
    samples.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
    return d
}

@main
struct DeepgramStreamHarness {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count >= 3 else { print("usage: harness <file.pcm> <normal|drop|offline> [speed]"); exit(2) }
        let mode = args[2]
        let speed = args.count > 3 ? Double(args[3]) ?? 2 : 2
        if mode == "offline" { UserDefaults.standard.set("127.0.0.1:9", forKey: "deepgramHost") }
        else { UserDefaults.standard.removeObject(forKey: "deepgramHost") }
        guard let key = DeepgramSettings.loadAPIKey() else { print("no key"); exit(2) }
        let pcm = try! Data(contentsOf: URL(fileURLWithPath: args[1]))
        let samples: [Int16] = pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        if mode == "rest" {   // разовая отправка 20-секундного куска (запасной путь №1)
            let wav = wavData(Array(samples.prefix(20 * 16000)))
            let t0 = Date()
            do {
                let text = try await DeepgramPrerecordedProvider(apiKey: key, language: "ru").transcribe(wav: wav)
                print(String(format: "=== rest: %.1fs\n", Date().timeIntervalSince(t0)) + text)
                print(text.contains("[Спикер") ? "RESULT PASS" : "RESULT FAIL"); exit(text.isEmpty ? 1 : 0)
            } catch { print("RESULT FAIL \(error)"); exit(1) }
        }

        let live = DeepgramLiveSession(apiKey: key, language: "ru")
        var committed: [Int: String] = [:]
        var fallbacks: [Int] = []
        var partials = 0
        live.onPartial = { _, _ in partials += 1 }
        live.onCommit = { seq, text in committed[seq] = text }
        live.onFallback = { seq, _ in fallbacks.append(seq); committed[seq] = "(whisper-запасной: кусок \(seq))" }
        live.onNotice = { print("  NOTICE: " + $0) }

        let frame = 1600, chunk = 20 * 16000
        var pos = 0, chunkStart = 0, seq = 0, dropped = false
        let t0 = Date()
        while pos < samples.count {
            let end = min(pos + frame, samples.count)
            live.feed(Array(samples[pos..<end]))
            pos = end
            if pos - chunkStart >= chunk || pos == samples.count {
                seq += 1
                live.registerChunk(seq: seq, wav: Data("wav\(seq)".utf8), start: chunkStart, end: pos)
                chunkStart = pos
            }
            if mode == "drop" && !dropped && pos >= 45 * 16000 { dropped = true; live.simulateConnectionDrop() }
            try? await Task.sleep(nanoseconds: UInt64(0.1 / speed * 1e9))
        }
        let fed = Date().timeIntervalSince(t0)
        await withCheckedContinuation { c in live.finish { c.resume() } }
        try? await Task.sleep(nanoseconds: 300_000_000)
        print("=== \(mode): audio \(samples.count / 16000)s, fed in \(Int(fed))s, chunks \(seq), committed by Deepgram \(committed.count - fallbacks.count), fallback \(fallbacks), live updates \(partials)")
        for k in committed.keys.sorted() { print("--- кусок \(k)\n\(committed[k]!)") }
        let ok: Bool
        switch mode {
        case "offline": ok = fallbacks.count == seq
        case "drop": ok = !fallbacks.isEmpty && fallbacks.count < seq && committed.count == seq
        default: ok = committed.count == seq   // каждый кусок получил текст (поток или запасной путь)
        }
        if mode == "normal" && !fallbacks.isEmpty {
            print("NOTE: \(fallbacks.count) из \(seq) кусков ушли в запасной путь (поток опоздал/оборвался)")
        }
        print(ok ? "RESULT PASS" : "RESULT FAIL")
        exit(ok ? 0 : 1)
    }
}
