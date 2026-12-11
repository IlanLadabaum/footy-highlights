import Foundation

/// Shows German names from German-language data sources (OpenLigaDB) in English, using the editable table in
/// `german-english.json`. A name the table doesn't know is shown in German.
public struct GermanNames: Sendable {
    let names: [String: String]

    public init(names: [String: String]) {
        self.names = names
    }

    public static func bundled() -> GermanNames {
        guard let url = Bundle.module.url(forResource: "german-english", withExtension: "json"),
            let data = try? Data(contentsOf: url),
            let file = try? JSONDecoder().decode(File.self, from: data)
        else { return GermanNames(names: [:]) }
        return GermanNames(names: file.names)
    }

    private struct File: Decodable { var names: [String: String] }

    /// "Deutschland" → "Germany", "3. Spieltag" → "Matchday 3", "Gruppe B" → "Group B",
    /// "Viertelfinale Hinspiele" → "Quarter-finals · 1st leg". Unknown text comes back unchanged.
    public func english(_ german: String) -> String {
        let text = german.trimmingCharacters(in: .whitespaces)
        if let exact = names[text] { return exact }
        if let number = Self.prefixNumber(text, suffix: ". Spieltag") { return "Matchday \(number)" }
        if text.hasPrefix("Gruppe ") { return "Group " + text.dropFirst("Gruppe ".count) }
        for (suffix, leg) in [
            (" Hinspiele", "1st leg"), (" Hinspiel", "1st leg"), (" Rückspiele", "2nd leg"), (" Rückspiel", "2nd leg"),
        ] where text.hasSuffix(suffix) {
            return "\(english(String(text.dropLast(suffix.count)))) · \(leg)"
        }
        return text
    }

    private static func prefixNumber(_ text: String, suffix: String) -> Int? {
        guard text.hasSuffix(suffix) else { return nil }
        return Int(text.dropLast(suffix.count))
    }
}
