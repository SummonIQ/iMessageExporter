import Foundation

/// Resolves `OPENAI_API_KEY` by checking, in order:
///
///   1. Process environment (`OPENAI_API_KEY`)
///   2. `~/Projects/.env.global`
///   3. `~/Projects/.env`
///   4. Any `~/Projects/*/.env` that has the key (first match wins)
///
/// The .env format supported: `KEY=value`, `KEY="value"`, `KEY='value'`,
/// optionally prefixed with `export `. `#` comments and blank lines ignored.
enum EnvLoader {

    struct KeySource {
        let value: String
        let origin: String   // human-readable: "env", "~/Projects/.env.global", etc.
    }

    static func findOpenAIKey() -> KeySource? {
        if let v = ProcessInfo.processInfo.environment["OPENAI_API_KEY"], !v.isEmpty {
            return KeySource(value: v, origin: "environment variable")
        }

        let home = NSString(string: "~").expandingTildeInPath
        let projects = "\(home)/Projects"

        let preferred = [
            "\(projects)/.env.global",
            "\(projects)/.env",
        ]
        for path in preferred {
            if let v = readKey("OPENAI_API_KEY", from: path) {
                return KeySource(value: v, origin: prettyPath(path))
            }
        }

        // Fall back to scanning sub-projects.
        let fm = FileManager.default
        if let entries = try? fm.contentsOfDirectory(atPath: projects) {
            for entry in entries.sorted() {
                let envPath = "\(projects)/\(entry)/.env"
                if let v = readKey("OPENAI_API_KEY", from: envPath) {
                    return KeySource(value: v, origin: prettyPath(envPath))
                }
                let envLocalPath = "\(projects)/\(entry)/.env.local"
                if let v = readKey("OPENAI_API_KEY", from: envLocalPath) {
                    return KeySource(value: v, origin: prettyPath(envLocalPath))
                }
            }
        }
        return nil
    }

    private static func prettyPath(_ path: String) -> String {
        let home = NSString(string: "~").expandingTildeInPath
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private static func readKey(_ key: String, from path: String) -> String? {
        guard FileManager.default.fileExists(atPath: path),
              let data = FileManager.default.contents(atPath: path),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return parseEnv(text)[key]
    }

    /// Very small .env parser. Handles:
    ///   KEY=value
    ///   KEY="value"
    ///   KEY='value'
    ///   export KEY=value
    ///   # comment
    ///   (blank line)
    static func parseEnv(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            var line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") {
                line = String(line.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)

            // Strip wrapping quotes
            if (value.hasPrefix("\"") && value.hasSuffix("\""))
                || (value.hasPrefix("'") && value.hasSuffix("'")),
               value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }

            // Strip trailing inline comment for unquoted values only — be conservative.
            // (If people have # in a URL value, leave it.)

            out[key] = value
        }
        return out
    }
}
