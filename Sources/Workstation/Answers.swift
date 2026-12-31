import CoreServices
import Foundation
import WSCore

// Instant answers for the palette. Pure and offline, except currency rates the user chooses to fetch.

enum Calculator {
    /// Recursive descent. Returns nil for anything that is not a complete expression.
    static func evaluate(_ text: String) -> Double? {
        let s = text.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "×", with: "*").replacingOccurrences(of: "÷", with: "/").replacingOccurrences(of: "−", with: "-").lowercased()
        var p = Parser(chars: Array(s.filter { !$0.isWhitespace }))
        guard s.contains(where: \.isNumber) || s.contains("pi"), p.chars.count < 300, let v = p.sum(), p.i == p.chars.count, v.isFinite, p.operations > 0 else { return nil }
        return v
    }
    static func format(_ v: Double) -> String { v.formatted(.number.grouping(.never).precision(.significantDigits(1...12))) }
    private struct Parser {
        let chars: [Character]; var i = 0, operations = 0, depth = 0
        mutating func eat(_ c: Character) -> Bool { if i < chars.count, chars[i] == c { i += 1; return true }; return false }
        mutating func sum() -> Double? {
            depth += 1; defer { depth -= 1 }; guard depth < 60, var v = product() else { return nil }
            while true {
                let plus = eat("+"); guard plus || eat("-") else { return v }
                operations += 1; let start = i; guard let r = product() else { return nil }
                // 200 + 10% means ten percent of 200.
                let x = i > start && chars[i - 1] == "%" ? v * r : r
                v = plus ? v + x : v - x
            }
        }
        mutating func product() -> Double? {
            guard var v = power() else { return nil }
            while true {
                if eat("*") { operations += 1; guard let r = power() else { return nil }; v *= r }
                else if eat("/") { operations += 1; guard let r = power(), r != 0 else { return nil }; v /= r }
                else { return v }
            }
        }
        mutating func power() -> Double? {
            if eat("-") { return power().map { -$0 } }
            guard let v = atom() else { return nil }
            if eat("^") { operations += 1; guard let r = power() else { return nil }; return pow(v, r) }
            return v
        }
        mutating func atom() -> Double? {
            var v: Double
            if eat("(") { guard let x = sum(), eat(")") else { return nil }; v = x }
            else if i < chars.count, chars[i].isLetter {
                var name = ""; while i < chars.count, chars[i].isLetter { name.append(chars[i]); i += 1 }
                let f: [String: (Double) -> Double] = ["sqrt": sqrt, "sin": sin, "cos": cos, "tan": tan, "ln": log, "log": log10, "abs": abs, "round": { $0.rounded() }]
                if name == "pi" { operations += 1; v = .pi } else {
                    guard let f = f[name], eat("("), let x = sum(), eat(")") else { return nil }; operations += 1; v = f(x)
                }
            } else {
                var n = ""; while i < chars.count, chars[i].isNumber || chars[i] == "." { n.append(chars[i]); i += 1 }
                guard let x = Double(n) else { return nil }; v = x
            }
            while eat("%") { operations += 1; v /= 100 }
            return v
        }
    }
}

enum UnitConverter {
    struct Answer: Equatable { let value: Double, from: String, to: String; var text: String { "\(Calculator.format(value)) \(to)" } }
    private static let units: [([String], Dimension)] = [
        (["mm"], UnitLength.millimeters), (["cm"], UnitLength.centimeters), (["m", "meter", "meters", "metre", "metres"], UnitLength.meters), (["km", "kilometers", "kilometres"], UnitLength.kilometers),
        (["in", "inch", "inches"], UnitLength.inches), (["ft", "foot", "feet"], UnitLength.feet), (["yd", "yards"], UnitLength.yards), (["mi", "mile", "miles"], UnitLength.miles),
        (["g", "grams"], UnitMass.grams), (["kg", "kilos", "kilograms"], UnitMass.kilograms), (["oz", "ounces"], UnitMass.ounces), (["lb", "lbs", "pounds"], UnitMass.pounds), (["st", "stone"], UnitMass.stones),
        (["c", "°c", "celsius"], UnitTemperature.celsius), (["f", "°f", "fahrenheit"], UnitTemperature.fahrenheit), (["k", "kelvin"], UnitTemperature.kelvin),
        (["ml"], UnitVolume.milliliters), (["l", "liters", "litres"], UnitVolume.liters), (["cup", "cups"], UnitVolume.cups), (["gal", "gallons"], UnitVolume.gallons), (["floz"], UnitVolume.fluidOunces), (["tbsp"], UnitVolume.tablespoons), (["tsp"], UnitVolume.teaspoons),
        (["kmh", "km/h", "kph"], UnitSpeed.kilometersPerHour), (["mph"], UnitSpeed.milesPerHour), (["m/s"], UnitSpeed.metersPerSecond), (["kn", "knots"], UnitSpeed.knots),
        (["sec", "seconds"], UnitDuration.seconds), (["min", "minutes"], UnitDuration.minutes), (["h", "hr", "hours"], UnitDuration.hours),
        (["kb"], UnitInformationStorage.kilobytes), (["mb"], UnitInformationStorage.megabytes), (["gb"], UnitInformationStorage.gigabytes), (["tb"], UnitInformationStorage.terabytes),
        (["kib"], UnitInformationStorage.kibibytes), (["mib"], UnitInformationStorage.mebibytes), (["gib"], UnitInformationStorage.gibibytes), (["tib"], UnitInformationStorage.tebibytes),
        (["mbps"], RateUnit.mbps), (["mb/s"], RateUnit.mbs), (["gbps"], RateUnit.gbps),
        (["j", "joules"], UnitEnergy.joules), (["kcal", "calories"], UnitEnergy.kilocalories), (["wh"], RateUnit.wh), (["kwh"], UnitEnergy.kilowattHours),
        (["sqm", "m2"], UnitArea.squareMeters), (["sqft", "ft2"], UnitArea.squareFeet), (["acres"], UnitArea.acres), (["ha", "hectares"], UnitArea.hectares), (["deg"], UnitAngle.degrees), (["rad"], UnitAngle.radians), (["psi"], UnitPressure.poundsForcePerSquareInch), (["bar"], UnitPressure.bars)]
    private enum RateUnit {
        nonisolated(unsafe) static let mbps = UnitInformationStorage(symbol: "Mbps", converter: UnitConverterLinear(coefficient: 1e6)), mbs = UnitInformationStorage(symbol: "MB/s", converter: UnitConverterLinear(coefficient: 8e6)), gbps = UnitInformationStorage(symbol: "Gbps", converter: UnitConverterLinear(coefficient: 1e9))
        nonisolated(unsafe) static let wh = UnitEnergy(symbol: "Wh", converter: UnitConverterLinear(coefficient: 3600))
    }
    static func split(_ text: String) -> (Double, String, String)? {
        guard let m = text.lowercased().wholeMatch(of: /\s*(-?[\d.,]+)\s*([^\d\s]\S*)\s+(?:in|to|as|=)\s+(\S+)\s*/), let v = Double(m.1.replacingOccurrences(of: ",", with: "")) else { return nil }
        return (v, String(m.2), String(m.3))
    }
    static func convert(_ text: String) -> Answer? {
        guard let (v, a, b) = split(text), let x = units.first(where: { $0.0.contains(a) })?.1, let y = units.first(where: { $0.0.contains(b) })?.1, x !== y, type(of: x).baseUnit().symbol == type(of: y).baseUnit().symbol,
              isRate(x) == isRate(y) else { return nil }
        let base = x.converter.baseUnitValue(fromValue: v)
        return Answer(value: y.converter.value(fromBaseUnitValue: base), from: x.symbol, to: y.symbol)
    }
    private static func isRate(_ u: Dimension) -> Bool { u === RateUnit.mbps || u === RateUnit.mbs || u === RateUnit.gbps }
}

/// Daily European Central Bank reference rates. Fetched only on request, always shown with their date.
struct Rates: Codable, Equatable {
    var date: String, perEuro: [String: Double]
    static let source = URL(string: "https://www.ecb.europa.eu/stats/eurofxref/eurofxref-daily.xml")!
    static func parse(_ xml: String) throws -> Rates {
        guard let d = xml.firstMatch(of: /time=['"](\d{4}-\d{2}-\d{2})['"]/) else { throw Problem("The rate file has no date") }
        var r = ["EUR": 1.0]
        for m in xml.matches(of: /currency=['"]([A-Z]{3})['"]\s+rate=['"]([\d.]+)['"]/) { r[String(m.1)] = Double(m.2) }
        guard r.count > 5 else { throw Problem("The rate file could not be read") }
        return Rates(date: String(d.1), perEuro: r)
    }
    func convert(_ text: String) -> String? {
        guard let (v, a, b) = UnitConverter.split(text), let x = perEuro[a.uppercased()], let y = perEuro[b.uppercased()] else { return nil }
        return "\((v / x * y).formatted(.number.precision(.fractionLength(2)))) \(b.uppercased())"
    }
}

enum Definitions {
    static func lookUp(_ word: String) -> String? {
        let w = word.trimmingCharacters(in: .whitespaces); guard !w.isEmpty else { return nil }
        return DCSCopyTextDefinition(nil, w as CFString, CFRange(location: 0, length: (w as NSString).length))?.takeRetainedValue() as String?
    }
}

/// Turns a plain sentence into a registered command. It only proposes. The normal checks and previews still apply.
enum Phrases {
    struct Guess: Equatable { let command: String, inputs: Inputs, reading: String }
    static func interpret(_ raw: String) -> Guess? {
        let s = raw.lowercased().trimmingCharacters(in: .whitespaces)
        func minutes(_ n: Substring, _ unit: Substring) -> Int { (Int(n) ?? 0) * (unit.hasPrefix("h") ? 60 : 1) }
        if let m = s.firstMatch(of: /(?:keep|stay)\b.*\bawake\b.*?(\d+)\s*(h|m)\w*/) { let n = minutes(m.1, m.2); return n > 0 ? .init(command: "power.wake", inputs: ["minutes": "\(n)"], reading: "Keep this Mac awake for \(n) minutes") : nil }
        if let m = s.firstMatch(of: /(?:timer|countdown)\b.*?(\d+)\s*(h|m)\w*/) { let n = minutes(m.1, m.2); return n > 0 ? .init(command: "productivity.countdown", inputs: ["minutes": "\(n)"], reading: "Start a \(n) minute countdown") : nil }
        if let m = s.firstMatch(of: /focus\b.*?(\d+)\s*(h|m)\w*/) { let n = minutes(m.1, m.2); return n > 0 ? .init(command: "productivity.focus", inputs: ["minutes": "\(n)"], reading: "Start a \(n) minute focus session") : nil }
        if let m = s.wholeMatch(of: /(?:note|remember)(?: that|:)?\s+(.+)/) { return .init(command: "productivity.note", inputs: ["text": String(raw.suffix(m.1.count))], reading: "Save a quick note") }
        if let m = s.wholeMatch(of: /(?:add task|todo|to do|remind me to)\s+(.+)/) { return .init(command: "productivity.task", inputs: ["title": String(raw.suffix(m.1.count))], reading: "Add a task") }
        if s.contains("window"), let side = ["left", "right"].first(where: s.contains) { return .init(command: "windows.\(side)", inputs: [:], reading: "Tile the front window to the \(side)") }
        if s.contains("window"), s.contains("other display") || s.contains("next display") || s.contains("other monitor") { return .init(command: "windows.nextDisplay", inputs: [:], reading: "Move the front window to the next display") }
        if s.contains("restore") || s.contains("undo mode"), s.contains("mode") || s.contains("settings") { return .init(command: "modes.restore", inputs: [:], reading: "Restore the settings the current mode changed") }
        if let m = s.firstMatch(of: /(?:start|enter|switch to|turn on)\s+(\w+)(?:\s+mode)?$/) { return .init(command: "modes.open", inputs: ["mode": String(m.1)], reading: "Preview \(m.1.capitalized) mode") }
        return nil
    }
}

enum Symbols {
    /// Names come from Unicode itself, so there is no table to maintain.
    static let all: [(character: String, name: String)] = {
        let ranges: [ClosedRange<UInt32>] = [0x1F300...0x1F64F, 0x1F680...0x1F6FF, 0x1F900...0x1F9FF, 0x1FA70...0x1FAFF, 0x2600...0x27BF, 0x2190...0x21FF, 0x2200...0x22FF, 0x20A0...0x20BF, 0x2300...0x23FF, 0x0391...0x03C9, 0x2010...0x2027]
        return ranges.flatMap { $0 }.compactMap { v in
            guard let u = Unicode.Scalar(v), let n = u.properties.name else { return nil }
            return (u.properties.isEmoji && !u.properties.isEmojiPresentation ? "\(u)\u{FE0F}" : String(u), n.lowercased())
        }
    }()
    static func search(_ q: String, limit: Int = 24) -> [(character: String, name: String)] {
        let words = q.lowercased().split(separator: " "); guard !words.isEmpty else { return [] }
        return Array(all.filter { s in words.allSatisfy { s.name.contains($0) } }.sorted { $0.name.count < $1.name.count }.prefix(limit))
    }
}

/// Watches typed characters for a snippet trigger. Holds at most the longest trigger, in memory only.
struct ExpansionMatcher {
    var snippets: [String: String]
    private var tail = ""
    init(_ s: [String: String]) { snippets = s }
    mutating func type(_ text: String) -> (delete: Int, insert: String)? {
        if text == "\u{8}" || text == "\u{7F}" { _ = tail.popLast(); return nil }
        guard text.count == 1, let c = text.first, !c.isNewline, c != "\t", c != " " else { tail = ""; return nil }
        tail = String((tail + text).suffix(snippets.keys.map(\.count).max() ?? 0))
        // Longest trigger wins.
        guard let hit = snippets.keys.filter({ !$0.isEmpty && tail.hasSuffix($0) }).max(by: { $0.count < $1.count }) else { return nil }
        tail = ""; return (hit.count, Self.fill(snippets[hit]!))
    }
    mutating func reset() { tail = "" }
    static func fill(_ s: String, now: Date = .now) -> String {
        s.replacingOccurrences(of: "{date}", with: now.formatted(date: .abbreviated, time: .omitted)).replacingOccurrences(of: "{time}", with: now.formatted(date: .omitted, time: .shortened)).replacingOccurrences(of: "{uuid}", with: UUID().uuidString)
    }
}
