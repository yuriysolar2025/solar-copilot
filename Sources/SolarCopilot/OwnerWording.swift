import Foundation

/// Как называть владельца в подсказках для модели (0.6.1). На машине автора — по имени, как раньше;
/// у всех остальных — нейтрально, чтобы копилот не подсказывал «голосом Юрия» чужому человеку.
enum OwnerWording {
    static let author = AppConfig.isDeveloperMachine
    static let nom = author ? "Юрий" : "пользователь"
    static let gen = author ? "Юрия" : "пользователя"
    static let genCaps = author ? "ЮРИЯ" : "ПОЛЬЗОВАТЕЛЯ"
    static let genFull = author ? "Юрия Солара" : "пользователя"
    static let expertise = author ? " (AI/боты/виллы/продажи/контент)" : ""
    static let business = author ? "Solar Property / 4bos / AI-агентам / автоматизации" : "его работе и проектам"
}
