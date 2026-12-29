//
//  WebUserscriptManager.swift
//  TeleGrab
//
//  Loads .js / .user.js userscripts from Documents/Userscripts, parses metadata headers,
//  wraps scripts with @match filtering, and converts enabled scripts to WKUserScript.
//

import Foundation
import SwiftUI
import WebKit

// MARK: - Userscript Models

enum UserscriptRunAt: String, Codable, Equatable, Sendable {
    case documentStart = "document-start"
    case documentEnd = "document-end"

    var wkInjectionTime: WKUserScriptInjectionTime {
        switch self {
        case .documentStart:
            return .atDocumentStart
        case .documentEnd:
            return .atDocumentEnd
        }
    }

    var badgeLabel: String {
        rawValue
    }
}

struct WebUserscriptMetadata: Equatable, Sendable {
    let name: String
    let matches: [String]
    let runAt: UserscriptRunAt
    let noFrames: Bool
}

struct WebUserscript: Identifiable, Equatable, Sendable {
    var id: String { fileName }

    let fileName: String
    let fileURL: URL
    let name: String
    let matches: [String]
    let runAt: UserscriptRunAt
    let noFrames: Bool
    let source: String
    var isEnabled: Bool

    var matchSummary: String {
        matches.isEmpty ? "All sites" : matches.joined(separator: ", ")
    }
}

// MARK: - Metadata Parser

enum WebUserscriptParser {
    private static let maxHeaderLines = 50

    static func parseMetadata(from source: String, fileName: String) -> WebUserscriptMetadata {
        let normalized = normalizeSource(source)
        let lines = normalized.components(separatedBy: "\n")

        let headerLines = extractHeaderLines(from: lines)

        var parsedName: String?
        var matchPatterns: [String] = []
        var includePatterns: [String] = []
        var runAt: UserscriptRunAt = .documentEnd
        var noFrames = false

        for line in headerLines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("//") else { continue }
            let commentBody = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
            guard commentBody.hasPrefix("@") else { continue }

            let directiveText = commentBody.dropFirst(1)
            let parts = directiveText.split(maxSplits: 1, omittingEmptySubsequences: true) { $0.isWhitespace }
            guard let rawDirective = parts.first else { continue }
            let directive = rawDirective.lowercased()
            let value = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""

            switch directive {
            case "name":
                if parsedName == nil && !value.isEmpty {
                    parsedName = value
                }
            case "match":
                if !value.isEmpty {
                    matchPatterns.append(value)
                }
            case "include":
                if !value.isEmpty {
                    includePatterns.append(value)
                }
            case "run-at":
                if value.lowercased() == "document-start" {
                    runAt = .documentStart
                } else {
                    runAt = .documentEnd
                }
            case "noframes":
                noFrames = true
            default:
                break
            }
        }

        let effectiveName = parsedName ?? fallbackName(from: fileName)
        let effectiveMatches = matchPatterns.isEmpty ? includePatterns : matchPatterns

        return WebUserscriptMetadata(
            name: effectiveName,
            matches: effectiveMatches,
            runAt: runAt,
            noFrames: noFrames
        )
    }

    private static func normalizeSource(_ raw: String) -> String {
        var text = raw
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func extractHeaderLines(from lines: [String]) -> [String] {
        var blockStartIndex: Int?
        for (index, line) in lines.prefix(maxHeaderLines * 2).enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("//") {
                let body = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces).lowercased()
                if body == "==userscript==" {
                    blockStartIndex = index + 1
                    break
                }
            }
        }

        if let start = blockStartIndex {
            var collected: [String] = []
            for line in lines[start...] {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    continue
                }
                guard trimmed.hasPrefix("//") else {
                    break
                }
                let body = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces).lowercased()
                if body == "==/userscript==" {
                    break
                }
                collected.append(line)
                if collected.count >= maxHeaderLines {
                    break
                }
            }
            return collected
        }

        // Fallback: inspect leading comment lines at the top of the file.
        var leading: [String] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if leading.isEmpty {
                    continue
                }
                continue
            }
            guard trimmed.hasPrefix("//") else {
                break
            }
            leading.append(line)
            if leading.count >= maxHeaderLines {
                break
            }
        }
        return leading
    }

    private static func fallbackName(from fileName: String) -> String {
        let lower = fileName.lowercased()
        let base: String
        if lower.hasSuffix(".user.js") {
            base = String(fileName.dropLast(".user.js".count))
        } else if lower.hasSuffix(".js") {
            base = String(fileName.dropLast(".js".count))
        } else {
            base = fileName
        }
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fileName : trimmed
    }
}

// MARK: - Match Pattern & Wrapper Builder

enum WebUserscriptURLMatcher {
    private static let regexMetaCharacters: Set<Character> = [
        "\\", ".", "+", "?", "^", "$", "(", ")", "[", "]", "{", "}", "|"
    ]

    static func regexPattern(forMatch rawPattern: String) -> String? {
        let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lower = trimmed.lowercased()
        if trimmed == "*" || lower == "<all_urls>" || trimmed == "*://*/*" || trimmed == "*://*" {
            return "^https?://.*$"
        }

        if let schemeRange = trimmed.range(of: "://") {
            let schemePart = String(trimmed[..<schemeRange.lowerBound])
            let remainder = String(trimmed[schemeRange.upperBound...])
            let schemeRegex = (schemePart == "*") ? "https?" : globToRegex(schemePart)

            let hostPart: String
            let pathPart: String
            if let slashIndex = remainder.firstIndex(of: "/") {
                hostPart = String(remainder[..<slashIndex])
                pathPart = String(remainder[slashIndex...])
            } else {
                hostPart = remainder
                pathPart = ""
            }

            guard !hostPart.isEmpty else { return nil }

            let hostRegex: String
            if hostPart == "*" {
                hostRegex = "[^/]+"
            } else if hostPart.hasPrefix("*.") {
                let baseHost = String(hostPart.dropFirst(2))
                guard !baseHost.isEmpty else { return nil }
                let escapedBase = globToRegex(baseHost)
                let portSuffix = baseHost.contains(":") ? "" : "(?::\\d+)?"
                hostRegex = "(?:[^/:]+\\.)?\(escapedBase)\(portSuffix)"
            } else {
                let escapedHost = globToRegex(hostPart)
                let portSuffix = hostPart.contains(":") ? "" : "(?::\\d+)?"
                hostRegex = "\(escapedHost)\(portSuffix)"
            }

            let pathRegex = pathPart.isEmpty ? "(?:/.*)?" : globToRegex(pathPart)
            return "^\(schemeRegex)://\(hostRegex)\(pathRegex)$"
        }

        return "^\(globToRegex(trimmed))$"
    }

    static func buildInjectedSource(for script: WebUserscript) -> String {
        let regexPatterns = script.matches.compactMap { regexPattern(forMatch: $0) }
        let patternsJSON = encodeJSONStringArray(regexPatterns)
        let nameJSON = encodeJSONString(script.name)

        return """
        (function() {
          var __tgPatterns = \(patternsJSON);
          if (__tgPatterns.length > 0) {
            var __tgHref = '';
            var __tgNoHash = '';
            try {
              __tgHref = String(window.location.href || '');
              __tgNoHash = __tgHref.split('#')[0];
            } catch (_) {
              return;
            }
            var __tgMatched = false;
            for (var __tgI = 0; __tgI < __tgPatterns.length; __tgI++) {
              try {
                var __tgRe = new RegExp(__tgPatterns[__tgI], 'i');
                if (__tgRe.test(__tgHref) || __tgRe.test(__tgNoHash)) {
                  __tgMatched = true;
                  break;
                }
              } catch (_) {}
            }
            if (!__tgMatched) return;
          }
          try {
            (function() {
        \(script.source)
            })();
          } catch (__tgErr) {
            try {
              console.error('[TeleGrab Userscript Error]', \(nameJSON), __tgErr);
            } catch (_) {}
          }
        })();
        """
    }

    private static func globToRegex(_ glob: String) -> String {
        var result = ""
        result.reserveCapacity(glob.count + 8)
        for char in glob {
            if char == "*" {
                result.append(".*")
            } else if regexMetaCharacters.contains(char) {
                result.append("\\")
                result.append(char)
            } else {
                result.append(char)
            }
        }
        return result
    }

    private static func encodeJSONStringArray(_ values: [String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: values, options: []),
              let json = String(data: data, encoding: .utf8)
        else {
            return "[]"
        }
        return json
    }

    private static func encodeJSONString(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let json = String(data: data, encoding: .utf8)
        else {
            return "\"Userscript\""
        }
        return json
    }
}

// MARK: - Userscript Manager

@MainActor
final class WebUserscriptManager: ObservableObject {
    static let directoryName = "Userscripts"
    static let disabledScriptsDefaultsKey = "webUserscriptsDisabledFiles"

    @Published private(set) var scripts: [WebUserscript] = []

    let directoryURL: URL

    private var disabledFileNames: Set<String>

    var enabledScripts: [WebUserscript] {
        scripts.filter(\.isEnabled)
    }

    var enabledCount: Int {
        scripts.reduce(0) { $0 + ($1.isEnabled ? 1 : 0) }
    }

    init(directoryURL: URL? = nil) {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            self.directoryURL = documentsURL.appendingPathComponent(Self.directoryName, isDirectory: true)
        }
        let savedDisabled = UserDefaults.standard.stringArray(forKey: Self.disabledScriptsDefaultsKey) ?? []
        self.disabledFileNames = Set(savedDisabled)
    }

    @discardableResult
    func ensureDirectoryExists() -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: directoryURL.path) {
            return true
        }
        do {
            try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    func reloadScripts() -> Bool {
        ensureDirectoryExists()
        let previous = scripts

        let resourceKeys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [.skipsHiddenFiles]
        ) else {
            scripts = []
            return previous != scripts
        }

        var loaded: [WebUserscript] = []
        for url in urls {
            let fileName = url.lastPathComponent
            let lowerName = fileName.lowercased()
            guard lowerName.hasSuffix(".js") else { continue }

            if let values = try? url.resourceValues(forKeys: resourceKeys),
               values.isDirectory == true {
                continue
            }

            guard let source = Self.readScriptSource(from: url) else { continue }
            let metadata = WebUserscriptParser.parseMetadata(from: source, fileName: fileName)
            let isEnabled = !disabledFileNames.contains(fileName)

            loaded.append(
                WebUserscript(
                    fileName: fileName,
                    fileURL: url,
                    name: metadata.name,
                    matches: metadata.matches,
                    runAt: metadata.runAt,
                    noFrames: metadata.noFrames,
                    source: source,
                    isEnabled: isEnabled
                )
            )
        }

        loaded.sort { lhs, rhs in
            let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if order != .orderedSame {
                return order == .orderedAscending
            }
            return lhs.fileName.localizedCaseInsensitiveCompare(rhs.fileName) == .orderedAscending
        }

        scripts = loaded
        return loaded != previous
    }

    @discardableResult
    func setEnabled(_ enabled: Bool, forFileName fileName: String) -> Bool {
        let wasDisabled = disabledFileNames.contains(fileName)
        let shouldDisable = !enabled
        guard wasDisabled != shouldDisable else {
            return false
        }

        if shouldDisable {
            disabledFileNames.insert(fileName)
        } else {
            disabledFileNames.remove(fileName)
        }
        UserDefaults.standard.set(disabledFileNames.sorted(), forKey: Self.disabledScriptsDefaultsKey)

        if let index = scripts.firstIndex(where: { $0.fileName == fileName }) {
            scripts[index].isEnabled = enabled
        }
        return true
    }

    func makeWKUserScript(for script: WebUserscript) -> WKUserScript {
        WKUserScript(
            source: WebUserscriptURLMatcher.buildInjectedSource(for: script),
            injectionTime: script.runAt.wkInjectionTime,
            forMainFrameOnly: script.noFrames
        )
    }

    private static func readScriptSource(from url: URL) -> String? {
        if let utf8 = try? String(contentsOf: url, encoding: .utf8) {
            return utf8
        }
        return try? String(contentsOf: url, encoding: .isoLatin1)
    }
}
