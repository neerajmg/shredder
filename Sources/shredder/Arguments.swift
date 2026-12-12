import Foundation

struct ParsedArguments {
    var positionals: [String] = []
    var flags: Set<String> = []
    var values: [String: String] = [:]
    /// Every value of options that may repeat (--name a --name b).
    var allValues: [String: [String]] = [:]

    func has(_ flag: String) -> Bool { flags.contains(flag) }

    func int(_ name: String, default fallback: Int) throws -> Int {
        guard let raw = values[name] else { return fallback }
        guard let value = Int(raw) else { throw UsageError("\(name) needs a number, got '\(raw)'") }
        return value
    }
}

struct UsageError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// Minimal parser: `--flag`, `--name value`, `--name=value`, and `--` to
/// end options (for file names that start with a dash).
enum ArgumentParser {
    static func parse(_ arguments: [String], flags: Set<String>, valued: Set<String>) throws -> ParsedArguments {
        var result = ParsedArguments()
        var index = 0
        var optionsEnded = false
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            if optionsEnded || !argument.hasPrefix("--") || argument == "-" {
                result.positionals.append(argument)
                continue
            }
            if argument == "--" {
                optionsEnded = true
                continue
            }
            var name = argument
            var inlineValue: String?
            if let equals = argument.firstIndex(of: "=") {
                name = String(argument[..<equals])
                inlineValue = String(argument[argument.index(after: equals)...])
            }
            if flags.contains(name) {
                guard inlineValue == nil else { throw UsageError("\(name) doesn't take a value") }
                result.flags.insert(name)
            } else if valued.contains(name) {
                let value: String
                if let inlineValue {
                    value = inlineValue
                } else {
                    guard index < arguments.count else { throw UsageError("\(name) needs a value") }
                    value = arguments[index]
                    index += 1
                }
                result.values[name] = value
                result.allValues[name, default: []].append(value)
            } else {
                throw UsageError("Unknown option \(name)")
            }
        }
        return result
    }
}
