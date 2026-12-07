import Foundation

struct ScanFilename: Codable {
    enum Pattern: String, CaseIterable, Codable {
        case name, dateThenName, nameThenDate, timestamp, custom

        var label: String {
            switch self {
            case .name: "Name only"
            case .dateThenName: "Date + Name"
            case .nameThenDate: "Name + Date"
            case .timestamp: "Date + Time"
            case .custom: "Custom"
            }
        }

        func template(separator: String) -> String? {
            switch self {
            case .name: "{name}"
            case .dateThenName: "{date}\(separator){name}"
            case .nameThenDate: "{name}\(separator){date}"
            case .timestamp: "{date}\(separator){time}"
            case .custom: nil
            }
        }

        var includesSeparator: Bool { self != .name && self != .custom }
    }

    enum DateFormat: String, CaseIterable, Codable {
        case yearFirst = "yyyy-MM-dd"
        case dayFirst = "dd.MM.yyyy"
        case compact = "yyyyMMdd"

        var label: String {
            switch self {
            case .yearFirst: "YYYY-MM-DD"
            case .dayFirst: "DD.MM.YYYY"
            case .compact: "YYYYMMDD"
            }
        }
    }

    enum TimeFormat: String, CaseIterable, Codable {
        case hoursMinutesSeconds = "HH-mm-ss"
        case hoursMinutes = "HH-mm"

        var label: String {
            switch self {
            case .hoursMinutesSeconds: "HH-MM-SS"
            case .hoursMinutes: "HH-MM"
            }
        }
    }

    enum Separator: String, CaseIterable, Codable {
        case automatic, dash, underscore, space

        var label: String {
            switch self {
            case .automatic: "Automatic"
            case .dash: "Dash"
            case .underscore: "Underscore"
            case .space: "Space"
            }
        }

        func text(for pattern: Pattern) -> String {
            switch self {
            case .automatic: pattern == .timestamp ? " " : " - "
            case .dash: " - "
            case .underscore: "_"
            case .space: " "
            }
        }
    }

    struct Options: Codable, Equatable {
        var pattern: Pattern = .name
        var customTemplate: String = "{date} - {name}"
        var dateFormat: DateFormat = .yearFirst
        var timeFormat: TimeFormat = .hoursMinutesSeconds
        var separator: Separator = .automatic

        var template: String { pattern.template(separator: separator.text(for: pattern)) ?? customTemplate }
        var includesName: Bool { template.contains("{name}") }
    }

    static let defaultTitle = "Scanned document"
    static let defaultFilename = defaultTitle + ".pdf"
    private static let forbidden = CharacterSet(charactersIn: "/\\:").union(.controlCharacters)
    private static let edgeCharacters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))

    var title: String = ""
    var options = Options()

    static func suggestedTitle(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.utf8.count <= 255, !trimmed.hasPrefix("."),
              name.rangeOfCharacter(from: forbidden) == nil else { return nil }
        let title = cleanStem(trimmed)
        return title.isEmpty ? nil : title
    }

    mutating func useSuggestedTitle(_ title: String) {
        self.title = title
        if !options.includesName { options.pattern = .name }
    }

    func filename(date: Date, pageCount: Int, timeZone: TimeZone = .current,
                  forSelection: Bool = false, redacted: Bool = false) -> String? {
        let name = Self.cleanStem(title)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = options.dateFormat.rawValue
        let day = formatter.string(from: date)
        formatter.dateFormat = options.timeFormat.rawValue
        let values = [
            "name": name.isEmpty ? Self.defaultTitle : name,
            "date": day,
            "time": formatter.string(from: date),
            "pages": String(pageCount)
        ]
        guard let expanded = Self.expand(options.template, values: values) else { return nil }
        let stem = Self.cleanStem(expanded)
        // Keep whole characters within 255 bytes, with room for the extension.
        let suffix = (forSelection ? " - Selected Pages" : "") + (redacted ? " - Redacted" : "")
        var limited = ""
        var available = 251 - suffix.utf8.count
        for character in stem {
            let length = character.utf8.count
            guard length <= available else { break }
            limited.append(character)
            available -= length
        }
        limited = limited.trimmingCharacters(in: Self.edgeCharacters)
        return limited.isEmpty ? nil : limited + suffix + ".pdf"
    }

    private static func cleanStem(_ input: String) -> String {
        let normalized = input.trimmingCharacters(in: edgeCharacters)
        let stem = normalized.lowercased().hasSuffix(".pdf") ? String(normalized.dropLast(4)) : normalized
        return stem.components(separatedBy: forbidden).joined(separator: "-")
            .trimmingCharacters(in: edgeCharacters)
    }

    private static func expand(_ template: String, values: [String: String]) -> String? {
        var output = ""
        var remainder = template[...]
        while let brace = remainder.firstIndex(where: { $0 == "{" || $0 == "}" }) {
            guard remainder[brace] == "{", let end = remainder[brace...].firstIndex(of: "}"),
                  let value = values[String(remainder[remainder.index(after: brace)..<end])] else { return nil }
            output += remainder[..<brace]
            output += value
            remainder = remainder[remainder.index(after: end)...]
        }
        return output + remainder
    }
}
