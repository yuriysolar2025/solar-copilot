import Foundation

/// Deepgram (облачное распознавание с разметкой говорящих). Основной движок звонков
/// с 22.11.2026; локальный whisper остаётся запасным (нет сети / ошибка Deepgram).
/// Ключ — `~/.config/deepgram/api_key` (600) или env `DEEPGRAM_API_KEY`. В лог/код не пишем.
enum DeepgramSettings {
    static let model = "nova-3"

    static func loadAPIKey() -> String? {
        if let env = ProcessInfo.processInfo.environment["DEEPGRAM_API_KEY"], !env.isEmpty { return env }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/deepgram/api_key")
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    /// Для теста запасного режима: `defaults write com.solar.copilot deepgramHost 127.0.0.1:9`.
    static var host: String {
        let h = UserDefaults.standard.string(forKey: "deepgramHost") ?? ""
        return h.isEmpty ? "api.deepgram.com" : h
    }

    static func listenURL(scheme: String, language: String, extra: [URLQueryItem]) -> URL? {
        var c = URLComponents()
        c.scheme = scheme
        let parts = host.split(separator: ":", maxSplits: 1)
        c.host = String(parts[0])
        if parts.count == 2, let p = Int(parts[1]) { c.port = p }
        c.path = "/v1/listen"
        c.queryItems = [
            URLQueryItem(name: "model", value: model),
            URLQueryItem(name: "language", value: language),
            URLQueryItem(name: "diarize", value: "true"),
            URLQueryItem(name: "smart_format", value: "true"),
            URLQueryItem(name: "punctuate", value: "true"),
        ] + extra
        return c.url
    }
}

/// Слово с меткой говорящего (время — секунды от начала записи).
struct DeepgramWord {
    let text: String
    let start: Double
    let end: Double
    let speaker: Int?
}

/// Формат меток в транскрипте: каждая смена говорящего — новая строка
/// `[Спикер N] текст` (N с 1). Строки без метки = запасной whisper (говорящий неизвестен).
enum SpeakerFormat {
    static func label(_ speaker: Int?) -> String {
        guard let s = speaker else { return "" }
        return "[Спикер \(s + 1)] "
    }

    static func render(_ words: [DeepgramWord]) -> String {
        var lines: [String] = []
        var cur: [String] = []
        var curSpeaker: Int? = nil
        for w in words {
            if !cur.isEmpty && w.speaker != curSpeaker {
                lines.append(label(curSpeaker) + cur.joined(separator: " "))
                cur = []
            }
            if cur.isEmpty { curSpeaker = w.speaker }
            cur.append(w.text)
        }
        if !cur.isEmpty { lines.append(label(curSpeaker) + cur.joined(separator: " ")) }
        return lines.joined(separator: "\n")
    }

    /// Текст без меток — для фильтра галлюцинаций.
    static func stripLabels(_ text: String) -> String {
        text.replacingOccurrences(of: #"\[Спикер \d+\] "#, with: "", options: .regularExpression)
    }

    static func parseWords(_ arr: [[String: Any]], offset: Double) -> [DeepgramWord] {
        arr.compactMap { w in
            let text = (w["punctuated_word"] as? String) ?? (w["word"] as? String) ?? ""
            guard !text.isEmpty else { return nil }
            let start = (w["start"] as? Double) ?? 0
            let end = (w["end"] as? Double) ?? start
            return DeepgramWord(text: text, start: offset + start, end: offset + end,
                                speaker: w["speaker"] as? Int)
        }
    }
}

/// Разовое распознавание куска WAV через REST `/v1/listen` (для запасного пути
/// и восстановления кусков). Метки говорящих внутри куска — свои (нумерация с нуля).
struct DeepgramPrerecordedProvider: TranscriptionProvider {
    let apiKey: String
    let language: String
    var timeout: TimeInterval = 20

    func transcribe(wav: Data) async throws -> String {
        guard let url = DeepgramSettings.listenURL(
            scheme: "https", language: language,
            extra: [URLQueryItem(name: "utterances", value: "true")]
        ) else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        req.httpBody = wav
        req.timeoutInterval = timeout
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "Deepgram", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "Deepgram HTTP \(http.statusCode)"])
        }
        return Self.parse(data)
    }

    static func parse(_ data: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = obj["results"] as? [String: Any] else { return "" }
        let channels = results["channels"] as? [[String: Any]]
        let alt = (channels?.first?["alternatives"] as? [[String: Any]])?.first
        if let words = alt?["words"] as? [[String: Any]], !words.isEmpty {
            return SpeakerFormat.render(SpeakerFormat.parseWords(words, offset: 0))
        }
        return (alt?["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Сначала основной провайдер, при любой ошибке — запасной.
struct FallbackTranscriptionProvider: TranscriptionProvider {
    let primary: TranscriptionProvider
    let fallback: TranscriptionProvider
    let primaryName: String
    let fallbackName: String

    func transcribe(wav: Data) async throws -> String {
        do {
            return try await primary.transcribe(wav: wav)
        } catch {
            AudioRecorder.log("STT \(primaryName) failed (\(error.localizedDescription)) → \(fallbackName)")
            return try await fallback.transcribe(wav: wav)
        }
    }
}
