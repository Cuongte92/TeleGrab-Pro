//
//  WebMediaExtractorService.swift
//  TeleGrab
//
//  Standalone Wrath-style Web Media Extractor module.
//  Supports:
//    1. Backend yt-dlp / gallery-dl extraction via the existing Colab FastAPI server.
//    2. Generic Native Swift fallback (HTML tags, JSON-LD, inline scripts, HLS .m3u8, DASH .mpd).
//    3. Independent local download tracking (direct URLSession streaming + native HLS segment merger).
//
//  Integration example (from any SwiftUI view without altering existing modules):
//      WebMediaExtractorView(initialURL: pageURL)
//

import CommonCrypto
import Foundation
import SwiftUI

// MARK: - Extraction Mode & Classification Models

enum WebMediaExtractionMode: String, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case backend = "backend"
    case native = "native"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto:
            return "Tự động"
        case .backend:
            return "Colab Server"
        case .native:
            return "Native Parser"
        }
    }
}

enum WebMediaExtractionEngine: String, Equatable, Sendable {
    case ytdlp = "yt-dlp"
    case galleryDL = "gallery-dl"
    case backendGeneric = "backend"
    case nativeHTML = "native-html"
    case nativeHLS = "native-hls"
    case nativeDASH = "native-dash"
    case nativeDirect = "native-direct"

    var displayName: String {
        switch self {
        case .ytdlp:
            return "yt-dlp"
        case .galleryDL:
            return "gallery-dl"
        case .backendGeneric:
            return "Colab Backend"
        case .nativeHTML:
            return "Native HTML/JSON"
        case .nativeHLS:
            return "Native HLS"
        case .nativeDASH:
            return "Native DASH"
        case .nativeDirect:
            return "Direct Media"
        }
    }

    var systemImageName: String {
        switch self {
        case .ytdlp, .backendGeneric:
            return "server.rack"
        case .galleryDL:
            return "photo.on.rectangle.angled"
        case .nativeHTML:
            return "chevron.left.forwardslash.chevron.right"
        case .nativeHLS, .nativeDASH:
            return "dot.radiowaves.left.and.right"
        case .nativeDirect:
            return "arrow.down.doc"
        }
    }
}

enum WebMediaFormatKind: String, CaseIterable, Equatable, Sendable {
    case videoWithAudio
    case videoOnly
    case audioOnly
    case hlsStream
    case dashManifest
    case galleryImage

    var displayLabel: String {
        switch self {
        case .videoWithAudio:
            return "Video + Audio"
        case .videoOnly:
            return "Video Only"
        case .audioOnly:
            return "Audio"
        case .hlsStream:
            return "HLS Stream"
        case .dashManifest:
            return "DASH"
        case .galleryImage:
            return "Gallery"
        }
    }

    var systemImageName: String {
        switch self {
        case .videoWithAudio:
            return "film"
        case .videoOnly:
            return "video"
        case .audioOnly:
            return "waveform"
        case .hlsStream:
            return "antenna.radiowaves.left.and.right"
        case .dashManifest:
            return "rectangle.stack"
        case .galleryImage:
            return "photo"
        }
    }

    var matchesVideoFilter: Bool {
        self == .videoWithAudio || self == .videoOnly
    }

    var matchesStreamFilter: Bool {
        self == .hlsStream || self == .dashManifest
    }
}

enum WebMediaFormatFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case video
    case audio
    case stream
    case gallery

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .all:
            return "Tất cả"
        case .video:
            return "Video"
        case .audio:
            return "Audio"
        case .stream:
            return "Stream"
        case .gallery:
            return "Gallery"
        }
    }

    func matches(_ format: WebMediaFormat) -> Bool {
        switch self {
        case .all:
            return true
        case .video:
            return format.kind.matchesVideoFilter
        case .audio:
            return format.kind == .audioOnly
        case .stream:
            return format.kind.matchesStreamFilter
        case .gallery:
            return format.kind == .galleryImage
        }
    }
}

// MARK: - Request, Format, Result & Error Models

struct WebMediaExtractionRequest: Equatable, Sendable {
    static let defaultUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

    let url: String
    let referer: String?
    let userAgent: String?
    let cookies: String?
    let mode: WebMediaExtractionMode
    let backendBaseURL: String?
    let backendEndpointPath: String?

    init(
        url: String,
        referer: String? = nil,
        userAgent: String? = nil,
        cookies: String? = nil,
        mode: WebMediaExtractionMode = .auto,
        backendBaseURL: String? = nil,
        backendEndpointPath: String? = nil
    ) {
        self.url = url
        self.referer = referer
        self.userAgent = userAgent
        self.cookies = cookies
        self.mode = mode
        self.backendBaseURL = backendBaseURL
        self.backendEndpointPath = backendEndpointPath
    }

    func normalizedTargetURL() throws -> URL {
        var trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WebMediaExtractorError.invalidURL
        }

        if !trimmed.contains("://") {
            let candidate = "https://\(trimmed)"
            if let testComponents = URLComponents(string: candidate),
               let host = testComponents.host,
               host.contains("."),
               !host.contains(" ") {
                trimmed = candidate
            }
        }

        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              let resolved = components.url
        else {
            throw WebMediaExtractorError.invalidURL
        }

        return resolved
    }

    func resolvedHTTPHeaders(defaultReferer: URL? = nil) -> [String: String] {
        var headers: [String: String] = [:]

        let trimmedUA = Self.cleanedOptional(userAgent)
        headers["User-Agent"] = trimmedUA ?? Self.defaultUserAgent

        if let ref = Self.cleanedOptional(referer) {
            headers["Referer"] = ref
        } else if let defaultReferer {
            headers["Referer"] = defaultReferer.absoluteString
        }

        if let cookieHeader = Self.cleanedOptional(cookies) {
            headers["Cookie"] = cookieHeader
        }

        return headers
    }

    static func cleanedOptional(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }
}

struct WebMediaFormat: Identifiable, Equatable, Sendable {
    let id: String
    let formatID: String?
    let title: String?
    let url: URL
    let ext: String
    let kind: WebMediaFormatKind
    let qualityLabel: String
    let width: Int?
    let height: Int?
    let fps: Double?
    let bitrateKbps: Double?
    let filesizeBytes: Int64?
    let videoCodec: String?
    let audioCodec: String?
    let mimeType: String?
    let formatNote: String?
    let requestHeaders: [String: String]
    let sourceEngine: WebMediaExtractionEngine

    var resolutionText: String? {
        if let width, let height, width > 0, height > 0 {
            return "\(width)×\(height)"
        }
        if let height, height > 0 {
            return "\(height)p"
        }
        return nil
    }

    var filesizeText: String? {
        guard let filesizeBytes, filesizeBytes > 0 else { return nil }
        return TeleGrabFormatters.formatBytes(filesizeBytes)
    }

    var bitrateText: String? {
        guard let bitrateKbps, bitrateKbps > 0 else { return nil }
        if bitrateKbps >= 1000 {
            return String(format: "%.1f Mbps", bitrateKbps / 1000.0)
        }
        return "\(Int(bitrateKbps.rounded())) kbps"
    }

    var fpsText: String? {
        guard let fps, fps > 0 else { return nil }
        if abs(fps.rounded() - fps) < 0.05 {
            return "\(Int(fps.rounded()))fps"
        }
        return String(format: "%.1ffps", fps)
    }

    var codecSummary: String? {
        let cleanedVideo = Self.cleanCodec(videoCodec)
        let cleanedAudio = Self.cleanCodec(audioCodec)
        let parts = [cleanedVideo, cleanedAudio].compactMap { $0 }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " / ")
    }

    var normalizedExtension: String {
        let cleaned = ext
            .trimmingCharacters(in: CharacterSet(charactersIn: ". \t\n\r"))
            .lowercased()
        if !cleaned.isEmpty {
            return cleaned
        }
        switch kind {
        case .hlsStream:
            return "m3u8"
        case .dashManifest:
            return "mpd"
        case .audioOnly:
            return "m4a"
        case .galleryImage:
            return "jpg"
        case .videoWithAudio, .videoOnly:
            return "mp4"
        }
    }

    var isDirectNativeDownloadable: Bool {
        kind != .dashManifest
    }

    func suggestedFileName(fallbackTitle: String?) -> String {
        let baseRaw: String
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            baseRaw = title
        } else if let fallbackTitle, !fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            baseRaw = fallbackTitle
        } else {
            let pathName = url.deletingPathExtension().lastPathComponent
            baseRaw = pathName.isEmpty || pathName == "/" ? "web_media" : pathName
        }

        let sanitizedStem = TeleGrabFormatters.sanitizeFileName(baseRaw)
        let stem = sanitizedStem.isEmpty ? "web_media" : String(sanitizedStem.prefix(100))

        let outputExt: String
        if kind == .hlsStream {
            outputExt = "mp4"
        } else {
            outputExt = normalizedExtension
        }

        let suffix: String
        if let height, height > 0, !stem.lowercased().contains("\(height)p") {
            suffix = "_\(height)p"
        } else {
            suffix = ""
        }

        if stem.lowercased().hasSuffix(".\(outputExt)") {
            return stem
        }
        return "\(stem)\(suffix).\(outputExt)"
    }

    private static func cleanCodec(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.lowercased() != "none",
              trimmed.lowercased() != "unknown"
        else {
            return nil
        }
        return trimmed
    }
}

struct WebMediaExtractionResult: Equatable, Sendable {
    let sourceURL: URL
    let title: String
    let thumbnailURL: URL?
    let uploader: String?
    let durationSeconds: Double?
    let engine: WebMediaExtractionEngine
    let extractorName: String?
    let formats: [WebMediaFormat]
    let fallbackNotice: String?
    let extractedAt: Date

    var formattedDuration: String? {
        guard let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 else {
            return nil
        }
        let total = Int(durationSeconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

enum WebMediaExtractorError: LocalizedError, Equatable, Sendable {
    case invalidURL
    case missingBackendServer
    case backendUnavailable(String)
    case backendUnsupported(String)
    case noMediaFound(String?)
    case networkFailed(String)
    case downloadFailed(String)
    case drmProtectedStream

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Link không hợp lệ. Vui lòng dán URL http:// hoặc https://."
        case .missingBackendServer:
            return "Chưa cấu hình Colab Server URL trong Settings. Chuyển sang chế độ Tự động hoặc Native Parser."
        case .backendUnavailable(let detail):
            return detail.isEmpty
                ? "Không thể kết nối Colab Server (yt-dlp/gallery-dl)."
                : "Colab Server không khả dụng: \(detail)"
        case .backendUnsupported(let detail):
            return detail.isEmpty
                ? "Backend chưa hỗ trợ endpoint hoặc đường dẫn này."
                : detail
        case .noMediaFound(let detail):
            if let detail, !detail.isEmpty {
                return "Không tìm thấy video/media khả dụng. \(detail)"
            }
            return "Không tìm thấy thẻ <video>, file .mp4, manifest .m3u8/.mpd hoặc media nhúng trong trang."
        case .networkFailed(let detail):
            return detail.isEmpty ? "Lỗi mạng khi phân tích URL." : detail
        case .downloadFailed(let detail):
            return detail.isEmpty ? "Tải xuống thất bại." : detail
        case .drmProtectedStream:
            return "Luồng stream này được bảo vệ DRM nên không thể tải trực tiếp trên thiết bị."
        }
    }
}

// MARK: - Independent Download Progress Models

enum WebMediaDownloadPhase: Equatable, Sendable {
    case preparing
    case downloading
    case merging
    case completed(fileURL: URL)
    case failed(message: String)
    case cancelled

    var isActive: Bool {
        switch self {
        case .preparing, .downloading, .merging:
            return true
        case .completed, .failed, .cancelled:
            return false
        }
    }

    var isTerminal: Bool {
        !isActive
    }

    var statusLabel: String {
        switch self {
        case .preparing:
            return "Đang chuẩn bị"
        case .downloading:
            return "Đang tải"
        case .merging:
            return "Đang ghép file"
        case .completed:
            return "Hoàn tất"
        case .failed:
            return "Lỗi"
        case .cancelled:
            return "Đã huỷ"
        }
    }
}

struct WebMediaDownloadTaskItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let format: WebMediaFormat
    var fileName: String
    var phase: WebMediaDownloadPhase
    var progress: Double
    var downloadedBytes: Int64
    var totalBytes: Int64
    var speedBytesPerSecond: Double
    var statusDetail: String
    let startedAt: Date

    var clampedProgress: Double {
        if case .completed = phase {
            return 1.0
        }
        guard progress.isFinite else { return 0 }
        return min(1.0, max(0.0, progress))
    }

    var percentText: String {
        "\(Int((clampedProgress * 100.0).rounded()))%"
    }

    var savedFileURL: URL? {
        if case .completed(let fileURL) = phase {
            return fileURL
        }
        return nil
    }
}

// MARK: - Shared Formatting & Sorting Helpers

private enum WebMediaHelpers {
    static let mediaExtensions: Set<String> = [
        "mp4", "m4v", "mov", "webm", "mkv", "avi", "flv", "3gp", "ts",
        "m3u8", "mpd",
        "m4a", "mp3", "aac", "opus", "ogg", "flac", "wav",
        "jpg", "jpeg", "png", "webp", "gif"
    ]

    static let videoExtensions: Set<String> = [
        "mp4", "m4v", "mov", "webm", "mkv", "avi", "flv", "3gp", "ts"
    ]

    static let audioExtensions: Set<String> = [
        "m4a", "mp3", "aac", "opus", "ogg", "flac", "wav"
    ]

    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif"
    ]

    static let ignoredAssetExtensions: Set<String> = [
        "js", "mjs", "css", "html", "htm", "php", "asp", "aspx", "jsp",
        "svg", "ico", "woff", "woff2", "ttf", "otf", "eot", "map", "xml", "json", "vtt", "srt"
    ]

    static func inferExtension(from url: URL, mimeType: String? = nil, fallback: String = "mp4") -> String {
        let pathExt = url.pathExtension.lowercased()
        if mediaExtensions.contains(pathExt) {
            return pathExt
        }

        let lowerFull = url.absoluteString.lowercased()
        if lowerFull.contains(".m3u8") { return "m3u8" }
        if lowerFull.contains(".mpd") { return "mpd" }
        if lowerFull.contains(".mp4") { return "mp4" }
        if lowerFull.contains(".webm") { return "webm" }
        if lowerFull.contains(".m4a") { return "m4a" }
        if lowerFull.contains(".mp3") { return "mp3" }

        if let mime = mimeType?.lowercased().split(separator: ";").first.map(String.init) {
            switch mime.trimmingCharacters(in: .whitespacesAndNewlines) {
            case "application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl":
                return "m3u8"
            case "application/dash+xml":
                return "mpd"
            case "video/mp4":
                return "mp4"
            case "video/webm":
                return "webm"
            case "video/quicktime":
                return "mov"
            case "video/x-matroska":
                return "mkv"
            case "video/mp2t":
                return "ts"
            case "audio/mp4", "audio/x-m4a":
                return "m4a"
            case "audio/mpeg":
                return "mp3"
            case "audio/aac":
                return "aac"
            case "audio/ogg", "audio/opus":
                return "opus"
            case "image/jpeg":
                return "jpg"
            case "image/png":
                return "png"
            case "image/webp":
                return "webp"
            case "image/gif":
                return "gif"
            default:
                break
            }
        }

        return fallback
    }

    static func parseInt(_ any: Any?) -> Int? {
        if let value = any as? Int { return value }
        if let value = any as? NSNumber { return value.intValue }
        if let text = any as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let value = Int(trimmed) { return value }
            if let dbl = Double(trimmed) { return Int(dbl) }
        }
        return nil
    }

    static func parseInt64(_ any: Any?) -> Int64? {
        if let value = any as? Int64 { return value }
        if let value = any as? Int { return Int64(value) }
        if let value = any as? NSNumber { return value.int64Value }
        if let text = any as? String {
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let value = Int64(cleaned) { return value }
            if let dbl = Double(cleaned), dbl.isFinite { return Int64(dbl) }
        }
        return nil
    }

    static func parseDouble(_ any: Any?) -> Double? {
        if let value = any as? Double, value.isFinite { return value }
        if let value = any as? NSNumber {
            let dbl = value.doubleValue
            return dbl.isFinite ? dbl : nil
        }
        if let text = any as? String {
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let dbl = Double(cleaned), dbl.isFinite { return dbl }
        }
        return nil
    }

    static func parseString(_ any: Any?) -> String? {
        if let text = any as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let num = any as? NSNumber {
            return num.stringValue
        }
        return nil
    }

    static func parseResolutionDimensions(_ raw: String?) -> (Int?, Int?) {
        guard let raw else { return (nil, nil) }
        guard let regex = try? NSRegularExpression(pattern: #"(\d{2,5})\s*[xX×]\s*(\d{2,5})"#) else {
            return (nil, nil)
        }
        let range = NSRange(raw.startIndex..., in: raw)
        guard let match = regex.firstMatch(in: raw, range: range),
              let wRange = Range(match.range(at: 1), in: raw),
              let hRange = Range(match.range(at: 2), in: raw)
        else {
            return (nil, nil)
        }
        return (Int(raw[wRange]), Int(raw[hRange]))
    }

    static func parseHeightHint(_ raw: String?) -> Int? {
        guard let raw else { return nil }
        let lower = raw.lowercased()
        if lower.contains("4k") || lower.contains("uhd") { return 2160 }
        if lower.contains("2k") || lower.contains("qhd") { return 1440 }
        if lower.contains("fhd") { return 1080 }
        if let regex = try? NSRegularExpression(pattern: #"(\d{3,4})\s*p\b"#),
           let match = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
           let range = Range(match.range(at: 1), in: lower),
           let value = Int(lower[range]),
           (144...4320).contains(value) {
            return value
        }
        if let digits = parseInt(raw), (144...4320).contains(digits) {
            return digits
        }
        return nil
    }

    static func makeUniqueFileURL(in directory: URL, preferredFileName: String) -> URL {
        let fm = FileManager.default
        let sanitized = TeleGrabFormatters.sanitizeFileName(preferredFileName)
        let baseName = sanitized.isEmpty ? "web_media.mp4" : sanitized
        let nsName = baseName as NSString
        let rawExt = nsName.pathExtension
        let stem = rawExt.isEmpty ? baseName : nsName.deletingPathExtension
        let extSuffix = rawExt.isEmpty ? "" : ".\(rawExt)"

        var candidate = directory.appendingPathComponent("\(stem)\(extSuffix)")
        var counter = 1
        while fm.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(stem) (\(counter))\(extSuffix)")
            counter += 1
        }
        return candidate
    }

    static func deduplicateAndSort(_ formats: [WebMediaFormat]) -> [WebMediaFormat] {
        var seenKeys = Set<String>()
        var unique: [WebMediaFormat] = []
        unique.reserveCapacity(formats.count)

        for item in formats {
            let dedupKey = "\(item.url.absoluteString)|\(item.formatID ?? "")|\(item.height ?? 0)|\(item.kind.rawValue)"
            if seenKeys.insert(dedupKey).inserted {
                unique.append(item)
            }
        }

        return unique.sorted { lhs, rhs in
            let lRank = kindPriority(lhs.kind)
            let rRank = kindPriority(rhs.kind)
            if lRank != rRank {
                return lRank < rRank
            }
            let lHeight = lhs.height ?? 0
            let rHeight = rhs.height ?? 0
            if lHeight != rHeight {
                return lHeight > rHeight
            }
            let lBitrate = lhs.bitrateKbps ?? 0
            let rBitrate = rhs.bitrateKbps ?? 0
            if lBitrate != rBitrate {
                return lBitrate > rBitrate
            }
            let lSize = lhs.filesizeBytes ?? 0
            let rSize = rhs.filesizeBytes ?? 0
            if lSize != rSize {
                return lSize > rSize
            }
            return lhs.qualityLabel.localizedCaseInsensitiveCompare(rhs.qualityLabel) == .orderedAscending
        }
    }

    private static func kindPriority(_ kind: WebMediaFormatKind) -> Int {
        switch kind {
        case .videoWithAudio:
            return 0
        case .hlsStream:
            return 1
        case .videoOnly:
            return 2
        case .audioOnly:
            return 3
        case .dashManifest:
            return 4
        case .galleryImage:
            return 5
        }
    }

    static func mergeHeaders(base: [String: String], extra: [String: String]) -> [String: String] {
        var merged = base
        for (key, value) in extra {
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty, !trimmedValue.isEmpty else { continue }
            // Avoid case-insensitive duplicates.
            if let existingKey = merged.keys.first(where: { $0.caseInsensitiveCompare(trimmedKey) == .orderedSame }) {
                merged.removeValue(forKey: existingKey)
            }
            merged[trimmedKey] = trimmedValue
        }
        return merged
    }

    static func decodeHTMLText(_ raw: String) -> String {
        var text = raw
        let namedEntities: [(String, String)] = [
            ("&amp;", "&"),
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&apos;", "'"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&nbsp;", " ")
        ]
        for (entity, replacement) in namedEntities {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }
        if let hexRegex = try? NSRegularExpression(pattern: #"&#x([0-9a-fA-F]+);"#) {
            let matches = hexRegex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            for match in matches.reversed() {
                if let full = Range(match.range(at: 0), in: text),
                   let codeRange = Range(match.range(at: 1), in: text),
                   let scalarValue = UInt32(text[codeRange], radix: 16),
                   let scalar = UnicodeScalar(scalarValue) {
                    text.replaceSubrange(full, with: String(scalar))
                }
            }
        }
        if let decRegex = try? NSRegularExpression(pattern: #"&#(\d+);"#) {
            let matches = decRegex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            for match in matches.reversed() {
                if let full = Range(match.range(at: 0), in: text),
                   let codeRange = Range(match.range(at: 1), in: text),
                   let scalarValue = UInt32(text[codeRange], radix: 10),
                   let scalar = UnicodeScalar(scalarValue) {
                    text.replaceSubrange(full, with: String(scalar))
                }
            }
        }
        return text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func unescapeEmbeddedURLString(_ raw: String) -> String {
        var value = raw
        value = value.replacingOccurrences(of: "\\/", with: "/")
        value = value.replacingOccurrences(of: "\\u002F", with: "/")
        value = value.replacingOccurrences(of: "\\u002f", with: "/")
        value = value.replacingOccurrences(of: "\\u0026", with: "&")
        value = value.replacingOccurrences(of: "\\u003D", with: "=")
        value = value.replacingOccurrences(of: "\\u003d", with: "=")
        value = value.replacingOccurrences(of: "\\u003F", with: "?")
        value = value.replacingOccurrences(of: "\\u003f", with: "?")
        value = value.replacingOccurrences(of: "\\u0025", with: "%")
        value = value.replacingOccurrences(of: "\\u003A", with: ":")
        value = value.replacingOccurrences(of: "\\u003a", with: ":")
        value = value.replacingOccurrences(of: "&amp;", with: "&")
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func resolveValidMediaURL(_ raw: String, relativeTo baseURL: URL) -> URL? {
        var cleaned = unescapeEmbeddedURLString(raw)
        while let last = cleaned.last, [",", ";", "\"", "'", ")", "]", "}", "\\"].contains(last) {
            cleaned.removeLast()
        }
        guard !cleaned.isEmpty else { return nil }
        let lower = cleaned.lowercased()
        if lower.hasPrefix("blob:") || lower.hasPrefix("data:") || lower.hasPrefix("javascript:") || lower.hasPrefix("mailto:") || lower.hasPrefix("#") {
            return nil
        }
        if cleaned.contains("${") || cleaned.contains("{{") || cleaned.contains("}}") || cleaned.contains("<%") || cleaned.contains(" ") {
            return nil
        }

        let resolved: URL?
        if cleaned.hasPrefix("//") {
            let scheme = baseURL.scheme ?? "https"
            resolved = URL(string: "\(scheme):\(cleaned)")
        } else {
            resolved = URL(string: cleaned, relativeTo: baseURL)?.absoluteURL
        }

        guard let finalURL = resolved,
              let scheme = finalURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = finalURL.host,
              !host.isEmpty
        else {
            return nil
        }

        let ext = finalURL.pathExtension.lowercased()
        if !ext.isEmpty && ignoredAssetExtensions.contains(ext) {
            return nil
        }

        return finalURL
    }
}

// MARK: - Backend yt-dlp / gallery-dl Client & Parser

private struct WebMediaBackendExtractPayload: Encodable, Sendable {
    let url: String
    let referer: String?
    let userAgent: String?
    let cookies: String?
    let headers: [String: String]
    let engines: [String]

    enum CodingKeys: String, CodingKey {
        case url
        case referer
        case userAgent = "user_agent"
        case cookies
        case headers
        case engines
    }
}

private struct WebMediaBackendClient: Sendable {
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 35
        config.timeoutIntervalForResource = 60
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config)
    }

    func extract(
        baseURL: URL,
        endpointPath: String?,
        targetURL: URL,
        request: WebMediaExtractionRequest,
        resolvedHeaders: [String: String]
    ) async throws -> WebMediaExtractionResult {
        let customPath = WebMediaExtractionRequest.cleanedOptional(endpointPath)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let candidatePaths: [String]
        if let customPath, !customPath.isEmpty {
            candidatePaths = [customPath]
        } else {
            candidatePaths = ["extract", "info"]
        }

        let payload = WebMediaBackendExtractPayload(
            url: targetURL.absoluteString,
            referer: WebMediaExtractionRequest.cleanedOptional(request.referer) ?? resolvedHeaders["Referer"],
            userAgent: WebMediaExtractionRequest.cleanedOptional(request.userAgent) ?? resolvedHeaders["User-Agent"],
            cookies: WebMediaExtractionRequest.cleanedOptional(request.cookies),
            headers: resolvedHeaders,
            engines: ["yt-dlp", "gallery-dl"]
        )
        let bodyData = try JSONEncoder().encode(payload)

        var lastError: WebMediaExtractorError?

        for (index, path) in candidatePaths.enumerated() {
            let endpoint = baseURL.appendingPathComponent(path)
            var urlRequest = URLRequest(url: endpoint)
            urlRequest.httpMethod = "POST"
            urlRequest.timeoutInterval = 35
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
            urlRequest.httpBody = bodyData

            do {
                let (data, response) = try await session.data(for: urlRequest)
                guard let http = response as? HTTPURLResponse else {
                    throw WebMediaExtractorError.backendUnavailable("Phản hồi không hợp lệ từ server.")
                }

                if (200..<300).contains(http.statusCode) {
                    return try WebMediaBackendParser.parse(
                        data: data,
                        sourceURL: targetURL,
                        baseHeaders: resolvedHeaders
                    )
                }

                if [502, 503, 504, 530].contains(http.statusCode) {
                    throw WebMediaExtractorError.backendUnavailable("Colab Tunnel hết hạn hoặc đang offline (HTTP \(http.statusCode)).")
                }

                let serverMessage = Self.extractErrorMessage(from: data)

                if (http.statusCode == 404 || http.statusCode == 405) && index < candidatePaths.count - 1 {
                    lastError = .backendUnsupported(serverMessage ?? "Endpoint /\(path) chưa có trên Colab Server.")
                    continue
                }

                if http.statusCode == 404 || http.statusCode == 405 {
                    throw WebMediaExtractorError.backendUnsupported(
                        serverMessage ?? "Colab Server hiện tại chưa hỗ trợ endpoint /extract (HTTP \(http.statusCode))."
                    )
                }

                if let msg = serverMessage, Self.isUnsupportedHint(msg) {
                    throw WebMediaExtractorError.backendUnsupported(msg)
                }

                throw WebMediaExtractorError.backendUnavailable(
                    serverMessage ?? "HTTP \(http.statusCode) từ Colab Server."
                )
            } catch let extractorError as WebMediaExtractorError {
                lastError = extractorError
                if case .backendUnsupported = extractorError, index < candidatePaths.count - 1 {
                    continue
                }
                throw extractorError
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError {
                if urlError.code == .cancelled {
                    throw CancellationError()
                }
                throw WebMediaExtractorError.backendUnavailable(urlError.localizedDescription)
            } catch {
                throw WebMediaExtractorError.backendUnavailable(error.localizedDescription)
            }
        }

        throw lastError ?? WebMediaExtractorError.backendUnsupported("Colab Server không phản hồi dữ liệu trích xuất.")
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        for key in ["error", "detail", "message"] {
            if let text = WebMediaHelpers.parseString(json[key]) {
                return text
            }
        }
        return nil
    }

    private static func isUnsupportedHint(_ message: String) -> Bool {
        let lower = message.lowercased()
        let hints = [
            "unsupported url",
            "no suitable extractor",
            "not supported",
            "extractor error",
            "unable to extract"
        ]
        return hints.contains { lower.contains($0) }
    }
}

private enum WebMediaBackendParser {
    static func parse(
        data: Data,
        sourceURL: URL,
        baseHeaders: [String: String]
    ) throws -> WebMediaExtractionResult {
        guard !data.isEmpty,
              let rawJSON = try? JSONSerialization.jsonObject(with: data)
        else {
            throw WebMediaExtractorError.backendUnavailable("JSON trả về từ backend không hợp lệ.")
        }

        // Top-level array (common for gallery-dl raw output)
        if let topArray = rawJSON as? [Any] {
            let formats = parseGalleryArray(
                topArray,
                sourceURL: sourceURL,
                baseHeaders: baseHeaders,
                engine: .galleryDL
            )
            guard !formats.isEmpty else {
                throw WebMediaExtractorError.noMediaFound("Backend trả về danh sách rỗng.")
            }
            return WebMediaExtractionResult(
                sourceURL: sourceURL,
                title: sourceURL.host ?? "Gallery",
                thumbnailURL: formats.first(where: { $0.kind == .galleryImage })?.url,
                uploader: nil,
                durationSeconds: nil,
                engine: .galleryDL,
                extractorName: "gallery-dl",
                formats: WebMediaHelpers.deduplicateAndSort(formats),
                fallbackNotice: nil,
                extractedAt: Date()
            )
        }

        guard let root = rawJSON as? [String: Any] else {
            throw WebMediaExtractorError.backendUnavailable("Định dạng dữ liệu backend không được hỗ trợ.")
        }

        let unwrapped = unwrapEnvelope(root)
        let rootHeaders = WebMediaHelpers.mergeHeaders(
            base: baseHeaders,
            extra: parseHeaderDictionary(unwrapped["http_headers"] ?? root["http_headers"])
        )

        let engineHint = (WebMediaHelpers.parseString(root["engine"])
            ?? WebMediaHelpers.parseString(unwrapped["engine"])
            ?? WebMediaHelpers.parseString(unwrapped["extractor_key"])
            ?? WebMediaHelpers.parseString(unwrapped["extractor"])
            ?? "").lowercased()

        let resolvedEngine: WebMediaExtractionEngine
        if engineHint.contains("gallery") {
            resolvedEngine = .galleryDL
        } else if engineHint.contains("yt") || unwrapped["formats"] != nil || unwrapped["extractor"] != nil {
            resolvedEngine = .ytdlp
        } else {
            resolvedEngine = .backendGeneric
        }

        let title = WebMediaHelpers.parseString(unwrapped["title"])
            ?? WebMediaHelpers.parseString(unwrapped["fulltitle"])
            ?? sourceURL.host
            ?? "Web Media"
        let uploader = WebMediaHelpers.parseString(unwrapped["uploader"])
            ?? WebMediaHelpers.parseString(unwrapped["channel"])
            ?? WebMediaHelpers.parseString(unwrapped["creator"])
        let duration = WebMediaHelpers.parseDouble(unwrapped["duration"])
        let extractorName = WebMediaHelpers.parseString(unwrapped["extractor_key"])
            ?? WebMediaHelpers.parseString(unwrapped["extractor"])
            ?? WebMediaHelpers.parseString(root["engine"])
        let thumbnailURL = parseThumbnailURL(from: unwrapped, relativeTo: sourceURL)

        var formats: [WebMediaFormat] = []

        if let rawFormats = unwrapped["formats"] as? [[String: Any]] {
            for (idx, dict) in rawFormats.enumerated() {
                if let parsed = parseYTDLPFormatDict(
                    dict,
                    index: idx,
                    fallbackTitle: title,
                    sourceURL: sourceURL,
                    defaultHeaders: rootHeaders,
                    engine: resolvedEngine
                ) {
                    formats.append(parsed)
                }
            }
        }

        // gallery-dl / generic array keys
        for arrayKey in ["gallery", "items", "media", "files", "images"] {
            if let array = unwrapped[arrayKey] as? [Any] {
                let itemEngine: WebMediaExtractionEngine = (arrayKey == "gallery" || arrayKey == "images") ? .galleryDL : resolvedEngine
                formats.append(contentsOf: parseGalleryArray(
                    array,
                    sourceURL: sourceURL,
                    baseHeaders: rootHeaders,
                    engine: itemEngine
                ))
            }
        }

        // yt-dlp playlist/entries fallback
        if let entries = unwrapped["entries"] as? [[String: Any]] {
            for (entryIndex, entry) in entries.prefix(30).enumerated() {
                let entryTitle = WebMediaHelpers.parseString(entry["title"]) ?? "\(title) #\(entryIndex + 1)"
                let entryHeaders = WebMediaHelpers.mergeHeaders(
                    base: rootHeaders,
                    extra: parseHeaderDictionary(entry["http_headers"])
                )
                if let entryFormats = entry["formats"] as? [[String: Any]], !entryFormats.isEmpty {
                    for (idx, dict) in entryFormats.enumerated() {
                        if let parsed = parseYTDLPFormatDict(
                            dict,
                            index: entryIndex * 1000 + idx,
                            fallbackTitle: entryTitle,
                            sourceURL: sourceURL,
                            defaultHeaders: entryHeaders,
                            engine: resolvedEngine
                        ) {
                            formats.append(parsed)
                        }
                    }
                } else if let directParsed = parseYTDLPFormatDict(
                    entry,
                    index: entryIndex,
                    fallbackTitle: entryTitle,
                    sourceURL: sourceURL,
                    defaultHeaders: entryHeaders,
                    engine: resolvedEngine
                ) {
                    formats.append(directParsed)
                }
            }
        }

        // Single direct URL field on root object
        if formats.isEmpty {
            if let directParsed = parseYTDLPFormatDict(
                unwrapped,
                index: 0,
                fallbackTitle: title,
                sourceURL: sourceURL,
                defaultHeaders: rootHeaders,
                engine: resolvedEngine
            ) {
                formats.append(directParsed)
            }
        }

        let sorted = WebMediaHelpers.deduplicateAndSort(formats)
        guard !sorted.isEmpty else {
            throw WebMediaExtractorError.backendUnsupported("Backend không tìm thấy format hợp lệ cho URL này.")
        }

        return WebMediaExtractionResult(
            sourceURL: sourceURL,
            title: title,
            thumbnailURL: thumbnailURL ?? sorted.first(where: { $0.kind == .galleryImage })?.url,
            uploader: uploader,
            durationSeconds: duration,
            engine: resolvedEngine,
            extractorName: extractorName,
            formats: sorted,
            fallbackNotice: nil,
            extractedAt: Date()
        )
    }

    private static func unwrapEnvelope(_ dict: [String: Any]) -> [String: Any] {
        for key in ["data", "result", "info"] {
            if let nested = dict[key] as? [String: Any] {
                return nested
            }
        }
        return dict
    }

    private static func parseHeaderDictionary(_ any: Any?) -> [String: String] {
        guard let rawDict = any as? [String: Any] else { return [:] }
        var headers: [String: String] = [:]
        for (key, value) in rawDict {
            if let str = WebMediaHelpers.parseString(value) {
                headers[key] = str
            }
        }
        return headers
    }

    private static func parseThumbnailURL(from dict: [String: Any], relativeTo baseURL: URL) -> URL? {
        if let thumbStr = WebMediaHelpers.parseString(dict["thumbnail"]),
           let url = WebMediaHelpers.resolveValidMediaURL(thumbStr, relativeTo: baseURL) {
            return url
        }
        if let thumbnails = dict["thumbnails"] as? [[String: Any]],
           let lastURL = thumbnails.compactMap({ WebMediaHelpers.parseString($0["url"]) }).last,
           let url = WebMediaHelpers.resolveValidMediaURL(lastURL, relativeTo: baseURL) {
            return url
        }
        return nil
    }

    private static func parseYTDLPFormatDict(
        _ dict: [String: Any],
        index: Int,
        fallbackTitle: String,
        sourceURL: URL,
        defaultHeaders: [String: String],
        engine: WebMediaExtractionEngine
    ) -> WebMediaFormat? {
        let rawURLString = WebMediaHelpers.parseString(dict["url"])
            ?? WebMediaHelpers.parseString(dict["manifest_url"])
            ?? WebMediaHelpers.parseString(dict["download_url"])
        guard let rawURLString,
              let mediaURL = WebMediaHelpers.resolveValidMediaURL(rawURLString, relativeTo: sourceURL)
        else {
            return nil
        }

        let extRaw = (WebMediaHelpers.parseString(dict["ext"])
            ?? WebMediaHelpers.parseString(dict["extension"])
            ?? "").lowercased()
        let proto = (WebMediaHelpers.parseString(dict["protocol"]) ?? "").lowercased()
        let note = WebMediaHelpers.parseString(dict["format_note"])

        if extRaw == "mhtml" || proto == "mhtml" || (note?.lowercased().contains("storyboard") == true) {
            return nil
        }

        let inferredExt = extRaw.isEmpty ? WebMediaHelpers.inferExtension(from: mediaURL) : extRaw
        var width = WebMediaHelpers.parseInt(dict["width"])
        var height = WebMediaHelpers.parseInt(dict["height"])
        if width == nil && height == nil,
           let resText = WebMediaHelpers.parseString(dict["resolution"]) {
            let dims = WebMediaHelpers.parseResolutionDimensions(resText)
            width = dims.0
            height = dims.1 ?? WebMediaHelpers.parseHeightHint(resText)
        }

        let fps = WebMediaHelpers.parseDouble(dict["fps"])
        let bitrate = WebMediaHelpers.parseDouble(dict["tbr"])
            ?? WebMediaHelpers.parseDouble(dict["vbr"])
            ?? WebMediaHelpers.parseDouble(dict["abr"])
        let filesize = WebMediaHelpers.parseInt64(dict["filesize"])
            ?? WebMediaHelpers.parseInt64(dict["filesize_approx"])
            ?? WebMediaHelpers.parseInt64(dict["size"])
        let vcodec = WebMediaHelpers.parseString(dict["vcodec"])
        let acodec = WebMediaHelpers.parseString(dict["acodec"])
        let mimeType = WebMediaHelpers.parseString(dict["mime_type"])
            ?? WebMediaHelpers.parseString(dict["mimeType"])
        let formatID = WebMediaHelpers.parseString(dict["format_id"])
            ?? WebMediaHelpers.parseString(dict["id"])
        let itemTitle = WebMediaHelpers.parseString(dict["title"])
            ?? WebMediaHelpers.parseString(dict["filename"])
            ?? fallbackTitle

        let kind = classifyFormat(
            url: mediaURL,
            ext: inferredExt,
            proto: proto,
            vcodec: vcodec,
            acodec: acodec,
            mimeType: mimeType,
            engine: engine
        )

        let qualityLabel = buildQualityLabel(
            kind: kind,
            width: width,
            height: height,
            bitrate: bitrate,
            note: note,
            ext: inferredExt,
            rawFormatLabel: WebMediaHelpers.parseString(dict["format"])
        )

        let mergedHeaders = WebMediaHelpers.mergeHeaders(
            base: defaultHeaders,
            extra: parseHeaderDictionary(dict["http_headers"])
        )

        let id = formatID.map { "\($0)-\(index)-\(mediaURL.absoluteString.hashValue)" }
            ?? "backend-\(index)-\(mediaURL.absoluteString.hashValue)"

        return WebMediaFormat(
            id: id,
            formatID: formatID,
            title: itemTitle,
            url: mediaURL,
            ext: inferredExt,
            kind: kind,
            qualityLabel: qualityLabel,
            width: width,
            height: height,
            fps: fps,
            bitrateKbps: bitrate,
            filesizeBytes: filesize,
            videoCodec: vcodec,
            audioCodec: acodec,
            mimeType: mimeType,
            formatNote: note,
            requestHeaders: mergedHeaders,
            sourceEngine: engine
        )
    }

    private static func parseGalleryArray(
        _ array: [Any],
        sourceURL: URL,
        baseHeaders: [String: String],
        engine: WebMediaExtractionEngine
    ) -> [WebMediaFormat] {
        var results: [WebMediaFormat] = []
        for (idx, element) in array.enumerated() {
            if let str = element as? String,
               let mediaURL = WebMediaHelpers.resolveValidMediaURL(str, relativeTo: sourceURL) {
                let ext = WebMediaHelpers.inferExtension(from: mediaURL, fallback: "jpg")
                let kind = WebMediaHelpers.videoExtensions.contains(ext) ? WebMediaFormatKind.videoWithAudio
                    : (ext == "m3u8" ? .hlsStream : .galleryImage)
                results.append(WebMediaFormat(
                    id: "gallery-\(idx)-\(mediaURL.absoluteString.hashValue)",
                    formatID: "item-\(idx + 1)",
                    title: mediaURL.lastPathComponent,
                    url: mediaURL,
                    ext: ext,
                    kind: kind,
                    qualityLabel: kind == .galleryImage ? "Ảnh #\(idx + 1)" : "Media #\(idx + 1)",
                    width: nil,
                    height: nil,
                    fps: nil,
                    bitrateKbps: nil,
                    filesizeBytes: nil,
                    videoCodec: nil,
                    audioCodec: nil,
                    mimeType: nil,
                    formatNote: nil,
                    requestHeaders: baseHeaders,
                    sourceEngine: engine
                ))
            } else if let dict = element as? [String: Any] {
                if let parsed = parseYTDLPFormatDict(
                    dict,
                    index: 2000 + idx,
                    fallbackTitle: WebMediaHelpers.parseString(dict["filename"]) ?? "Gallery #\(idx + 1)",
                    sourceURL: sourceURL,
                    defaultHeaders: baseHeaders,
                    engine: engine
                ) {
                    results.append(parsed)
                }
            }
        }
        return results
    }

    private static func classifyFormat(
        url: URL,
        ext: String,
        proto: String,
        vcodec: String?,
        acodec: String?,
        mimeType: String?,
        engine: WebMediaExtractionEngine
    ) -> WebMediaFormatKind {
        let lowerURL = url.absoluteString.lowercased()
        let lowerExt = ext.lowercased()
        let lowerMime = (mimeType ?? "").lowercased()

        if lowerExt == "m3u8" || proto.contains("m3u8") || lowerURL.contains(".m3u8") || lowerMime.contains("mpegurl") {
            return .hlsStream
        }
        if lowerExt == "mpd" || proto.contains("dash") || lowerURL.contains(".mpd") || lowerMime.contains("dash+xml") {
            return .dashManifest
        }
        if engine == .galleryDL && WebMediaHelpers.imageExtensions.contains(lowerExt) {
            return .galleryImage
        }
        if WebMediaHelpers.imageExtensions.contains(lowerExt) || lowerMime.hasPrefix("image/") {
            return .galleryImage
        }

        let hasNoVideo = vcodec?.lowercased() == "none"
        let hasNoAudio = acodec?.lowercased() == "none"
        if hasNoVideo || WebMediaHelpers.audioExtensions.contains(lowerExt) || lowerMime.hasPrefix("audio/") {
            return .audioOnly
        }
        if hasNoAudio {
            return .videoOnly
        }
        return .videoWithAudio
    }

    private static func buildQualityLabel(
        kind: WebMediaFormatKind,
        width: Int?,
        height: Int?,
        bitrate: Double?,
        note: String?,
        ext: String,
        rawFormatLabel: String?
    ) -> String {
        if let height, height > 0 {
            return "\(height)p"
        }
        if let note, !note.isEmpty {
            return note
        }
        if kind == .audioOnly, let bitrate, bitrate > 0 {
            return "\(Int(bitrate.rounded())) kbps"
        }
        if let rawFormatLabel, !rawFormatLabel.isEmpty, rawFormatLabel.count <= 32 {
            return rawFormatLabel
        }
        if let width, width > 0 {
            return "\(width)w"
        }
        return "\(kind.displayLabel) (\(ext.uppercased()))"
    }
}

// MARK: - Bounded HTTP Fetcher (Header-first, Never Loads Large Videos Into RAM)

private struct WebMediaBoundedResponse: Sendable {
    let response: HTTPURLResponse
    let data: Data
    let stoppedForDirectMedia: Bool
}

private final class WebMediaBoundedFetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<WebMediaBoundedResponse, Error>?
    private var response: HTTPURLResponse?
    private var data = Data()
    private var maxBytes: Int = 3 * 1024 * 1024
    private var shortCircuitDirectMedia: Bool = false
    private var stoppedForDirectMedia: Bool = false
    private var didFinish: Bool = false
    private weak var activeTask: URLSessionDataTask?
    private var session: URLSession?

    static func fetch(
        request: URLRequest,
        maxBytes: Int,
        timeoutInterval: TimeInterval,
        shortCircuitDirectMedia: Bool
    ) async throws -> WebMediaBoundedResponse {
        let fetcher = WebMediaBoundedFetcher()
        fetcher.maxBytes = maxBytes
        fetcher.shortCircuitDirectMedia = shortCircuitDirectMedia

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutInterval
        config.timeoutIntervalForResource = max(timeoutInterval + 10, 25)
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: fetcher, delegateQueue: nil)
        fetcher.session = session

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                fetcher.lock.lock()
                fetcher.continuation = continuation
                let task = session.dataTask(with: request)
                fetcher.activeTask = task
                fetcher.lock.unlock()
                task.resume()
            }
        } onCancel: {
            fetcher.cancel()
        }
    }

    func cancel() {
        lock.lock()
        let task = activeTask
        lock.unlock()
        task?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(with: .failure(WebMediaExtractorError.networkFailed("Phản hồi HTTP không hợp lệ.")))
            return
        }

        lock.lock()
        self.response = http
        let shouldShortCircuit = shortCircuitDirectMedia && Self.isDirectBinaryMedia(response: http)
        if shouldShortCircuit {
            stoppedForDirectMedia = true
            lock.unlock()
            completionHandler(.cancel)
            finish(with: .success(WebMediaBoundedResponse(
                response: http,
                data: Data(),
                stoppedForDirectMedia: true
            )))
            return
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        lock.lock()
        let remaining = maxBytes - data.count
        if remaining > 0 {
            if chunk.count <= remaining {
                data.append(chunk)
                lock.unlock()
                return
            } else {
                data.append(chunk.prefix(remaining))
                let capturedResponse = response
                let capturedData = data
                lock.unlock()
                dataTask.cancel()
                if let capturedResponse {
                    finish(with: .success(WebMediaBoundedResponse(
                        response: capturedResponse,
                        data: capturedData,
                        stoppedForDirectMedia: false
                    )))
                }
                return
            }
        }
        lock.unlock()
        dataTask.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let alreadyFinished = didFinish
        let capturedResponse = response
        let capturedData = data
        let wasDirectStop = stoppedForDirectMedia
        lock.unlock()

        if alreadyFinished {
            session.finishTasksAndInvalidate()
            return
        }

        if let error {
            let nsError = error as NSError
            if wasDirectStop, let capturedResponse {
                finish(with: .success(WebMediaBoundedResponse(
                    response: capturedResponse,
                    data: Data(),
                    stoppedForDirectMedia: true
                )))
                return
            }
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                finish(with: .failure(CancellationError()))
                return
            }
            finish(with: .failure(WebMediaExtractorError.networkFailed(error.localizedDescription)))
            return
        }

        guard let capturedResponse else {
            finish(with: .failure(WebMediaExtractorError.networkFailed("Không nhận được phản hồi từ trang web.")))
            return
        }

        finish(with: .success(WebMediaBoundedResponse(
            response: capturedResponse,
            data: capturedData,
            stoppedForDirectMedia: wasDirectStop
        )))
    }

    private func finish(with result: Result<WebMediaBoundedResponse, Error>) {
        lock.lock()
        guard !didFinish else {
            lock.unlock()
            return
        }
        didFinish = true
        let cont = continuation
        continuation = nil
        let activeSession = session
        session = nil
        lock.unlock()

        activeSession?.finishTasksAndInvalidate()
        switch result {
        case .success(let value):
            cont?.resume(returning: value)
        case .failure(let error):
            cont?.resume(throwing: error)
        }
    }

    private static func isDirectBinaryMedia(response: HTTPURLResponse) -> Bool {
        guard (200..<300).contains(response.statusCode) else { return false }
        let mime = (response.mimeType ?? "").lowercased()
        if mime.contains("mpegurl") || mime.contains("dash+xml") || mime.contains("html") || mime.contains("json") || mime.hasPrefix("text/") {
            return false
        }
        if mime.hasPrefix("video/") || mime.hasPrefix("audio/") || mime.hasPrefix("image/") {
            return true
        }
        if mime == "application/octet-stream", let finalURL = response.url {
            let ext = finalURL.pathExtension.lowercased()
            return WebMediaHelpers.videoExtensions.contains(ext)
                || WebMediaHelpers.audioExtensions.contains(ext)
                || WebMediaHelpers.imageExtensions.contains(ext)
        }
        return false
    }
}

// MARK: - Generic Native Fallback Client & Parser

private struct WebMediaNativeClient: Sendable {
    private static let maxHTMLBytes = 3 * 1024 * 1024
    private static let maxManifestBytes = 2 * 1024 * 1024

    func extract(
        targetURL: URL,
        headers: [String: String],
        fallbackNotice: String? = nil
    ) async throws -> WebMediaExtractionResult {
        var request = URLRequest(url: targetURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let bounded = try await WebMediaBoundedFetcher.fetch(
            request: request,
            maxBytes: Self.maxHTMLBytes,
            timeoutInterval: 20,
            shortCircuitDirectMedia: true
        )
        let http = bounded.response
        let finalURL = http.url ?? targetURL

        guard (200..<400).contains(http.statusCode) else {
            throw WebMediaExtractorError.networkFailed("Trang web trả về mã HTTP \(http.statusCode).")
        }

        let mime = (http.mimeType ?? "").lowercased()
        let contentLength: Int64? = http.expectedContentLength > 0 ? http.expectedContentLength : nil

        // Direct binary media (never downloaded into memory during analysis)
        if bounded.stoppedForDirectMedia {
            let ext = WebMediaHelpers.inferExtension(from: finalURL, mimeType: mime, fallback: "mp4")
            let kind: WebMediaFormatKind
            if WebMediaHelpers.audioExtensions.contains(ext) || mime.hasPrefix("audio/") {
                kind = .audioOnly
            } else if WebMediaHelpers.imageExtensions.contains(ext) || mime.hasPrefix("image/") {
                kind = .galleryImage
            } else {
                kind = .videoWithAudio
            }
            let title = finalURL.deletingPathExtension().lastPathComponent
            let cleanTitle = title.isEmpty || title == "/" ? (finalURL.host ?? "Direct Media") : title
            let format = WebMediaFormat(
                id: "direct-\(finalURL.absoluteString.hashValue)",
                formatID: "direct",
                title: cleanTitle,
                url: finalURL,
                ext: ext,
                kind: kind,
                qualityLabel: kind == .galleryImage ? "Ảnh gốc" : "Link gốc (\(ext.uppercased()))",
                width: nil,
                height: nil,
                fps: nil,
                bitrateKbps: nil,
                filesizeBytes: contentLength,
                videoCodec: nil,
                audioCodec: nil,
                mimeType: mime.isEmpty ? nil : mime,
                formatNote: "Direct URL",
                requestHeaders: headers,
                sourceEngine: .nativeDirect
            )
            return WebMediaExtractionResult(
                sourceURL: finalURL,
                title: cleanTitle,
                thumbnailURL: kind == .galleryImage ? finalURL : nil,
                uploader: finalURL.host,
                durationSeconds: nil,
                engine: .nativeDirect,
                extractorName: "Direct Media",
                formats: [format],
                fallbackNotice: fallbackNotice,
                extractedAt: Date()
            )
        }

        let bodyText = decodeText(from: bounded.data)

        // Direct HLS playlist
        if mime.contains("mpegurl") || finalURL.pathExtension.lowercased() == "m3u8" || bodyText.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") {
            let hlsFormats = WebMediaNativeParser.parseHLSPlaylist(
                content: bodyText,
                playlistURL: finalURL,
                headers: headers,
                title: finalURL.deletingPathExtension().lastPathComponent
            )
            guard !hlsFormats.isEmpty else {
                throw WebMediaExtractorError.noMediaFound("Playlist HLS rỗng hoặc không hợp lệ.")
            }
            return WebMediaExtractionResult(
                sourceURL: finalURL,
                title: finalURL.deletingPathExtension().lastPathComponent.isEmpty ? (finalURL.host ?? "HLS Stream") : finalURL.deletingPathExtension().lastPathComponent,
                thumbnailURL: nil,
                uploader: finalURL.host,
                durationSeconds: nil,
                engine: .nativeHLS,
                extractorName: "Native HLS Parser",
                formats: WebMediaHelpers.deduplicateAndSort(hlsFormats),
                fallbackNotice: fallbackNotice,
                extractedAt: Date()
            )
        }

        // Direct DASH manifest
        if mime.contains("dash+xml") || finalURL.pathExtension.lowercased() == "mpd" || bodyText.contains("<MPD") {
            let dashFormats = WebMediaNativeParser.parseDASHManifest(
                content: bodyText,
                manifestURL: finalURL,
                headers: headers,
                title: finalURL.deletingPathExtension().lastPathComponent
            )
            guard !dashFormats.isEmpty else {
                throw WebMediaExtractorError.noMediaFound("Manifest DASH không chứa luồng khả dụng.")
            }
            return WebMediaExtractionResult(
                sourceURL: finalURL,
                title: finalURL.deletingPathExtension().lastPathComponent.isEmpty ? (finalURL.host ?? "DASH Stream") : finalURL.deletingPathExtension().lastPathComponent,
                thumbnailURL: nil,
                uploader: finalURL.host,
                durationSeconds: nil,
                engine: .nativeDASH,
                extractorName: "Native DASH Parser",
                formats: WebMediaHelpers.deduplicateAndSort(dashFormats),
                fallbackNotice: fallbackNotice,
                extractedAt: Date()
            )
        }

        // HTML / Embedded JSON scan
        let parsedPage = WebMediaNativeParser.parseHTMLPage(
            html: bodyText,
            pageURL: finalURL,
            headers: headers
        )

        var collectedFormats = parsedPage.formats

        // Concurrent bounded enrichment pass: expand up to 3 HLS, 2 DASH, and HEAD-probe up to 5 direct URLs
        let hlsCandidates = Array(
            collectedFormats
                .filter { $0.kind == .hlsStream }
                .prefix(3)
        )
        let dashCandidates = Array(
            collectedFormats
                .filter { $0.kind == .dashManifest }
                .prefix(2)
        )
        let probeCandidates = Array(
            collectedFormats
                .filter { ($0.kind == .videoWithAudio || $0.kind == .videoOnly || $0.kind == .audioOnly) && $0.filesizeBytes == nil }
                .prefix(5)
        )

        let enriched = await enrichCandidates(
            hlsCandidates: hlsCandidates,
            dashCandidates: dashCandidates,
            probeCandidates: probeCandidates,
            title: parsedPage.title,
            headers: headers
        )

        if !enriched.extraFormats.isEmpty {
            collectedFormats.append(contentsOf: enriched.extraFormats)
        }

        if !enriched.headInfoByURL.isEmpty {
            collectedFormats = collectedFormats.map { item in
                guard let headInfo = enriched.headInfoByURL[item.url.absoluteString] else {
                    return item
                }
                let updatedExt = item.ext.isEmpty ? WebMediaHelpers.inferExtension(from: item.url, mimeType: headInfo.mimeType) : item.ext
                return WebMediaFormat(
                    id: item.id,
                    formatID: item.formatID,
                    title: item.title,
                    url: item.url,
                    ext: updatedExt,
                    kind: item.kind,
                    qualityLabel: item.qualityLabel,
                    width: item.width,
                    height: item.height,
                    fps: item.fps,
                    bitrateKbps: item.bitrateKbps,
                    filesizeBytes: item.filesizeBytes ?? headInfo.contentLength,
                    videoCodec: item.videoCodec,
                    audioCodec: item.audioCodec,
                    mimeType: item.mimeType ?? headInfo.mimeType,
                    formatNote: item.formatNote,
                    requestHeaders: item.requestHeaders,
                    sourceEngine: item.sourceEngine
                )
            }
        }

        let finalFormats = WebMediaHelpers.deduplicateAndSort(collectedFormats)
        guard !finalFormats.isEmpty else {
            throw WebMediaExtractorError.noMediaFound(
                "Trang này có thể tải video bằng JavaScript động hoặc cần cookie/Colab yt-dlp."
            )
        }

        let dominantEngine: WebMediaExtractionEngine
        if finalFormats.contains(where: { $0.sourceEngine == .nativeHTML }) {
            dominantEngine = .nativeHTML
        } else if finalFormats.contains(where: { $0.sourceEngine == .nativeHLS }) {
            dominantEngine = .nativeHLS
        } else if finalFormats.contains(where: { $0.sourceEngine == .nativeDASH }) {
            dominantEngine = .nativeDASH
        } else {
            dominantEngine = .nativeHTML
        }

        return WebMediaExtractionResult(
            sourceURL: finalURL,
            title: parsedPage.title,
            thumbnailURL: parsedPage.thumbnailURL,
            uploader: finalURL.host,
            durationSeconds: parsedPage.durationSeconds,
            engine: dominantEngine,
            extractorName: "Generic HTML/Stream Parser",
            formats: finalFormats,
            fallbackNotice: fallbackNotice,
            extractedAt: Date()
        )
    }

    private struct HeadProbeInfo: Sendable {
        let urlKey: String
        let contentLength: Int64?
        let mimeType: String?
    }

    private struct EnrichmentResult: Sendable {
        var extraFormats: [WebMediaFormat] = []
        var headInfoByURL: [String: HeadProbeInfo] = [:]
    }

    private func enrichCandidates(
        hlsCandidates: [WebMediaFormat],
        dashCandidates: [WebMediaFormat],
        probeCandidates: [WebMediaFormat],
        title: String,
        headers: [String: String]
    ) async -> EnrichmentResult {
        await withTaskGroup(of: (extra: [WebMediaFormat], head: HeadProbeInfo?).self) { group in
            for candidate in hlsCandidates {
                group.addTask {
                    let extras = await Self.expandHLS(url: candidate.url, headers: headers, title: title)
                    return (extras, nil)
                }
            }
            for candidate in dashCandidates {
                group.addTask {
                    let extras = await Self.expandDASH(url: candidate.url, headers: headers, title: title)
                    return (extras, nil)
                }
            }
            for candidate in probeCandidates {
                group.addTask {
                    let info = await Self.probeHEAD(url: candidate.url, headers: headers)
                    return ([], info)
                }
            }

            var output = EnrichmentResult()
            for await partial in group {
                output.extraFormats.append(contentsOf: partial.extra)
                if let head = partial.head {
                    output.headInfoByURL[head.urlKey] = head
                }
            }
            return output
        }
    }

    private static func expandHLS(url: URL, headers: [String: String], title: String) async -> [WebMediaFormat] {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 8
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }

        guard let result = try? await WebMediaBoundedFetcher.fetch(
            request: req,
            maxBytes: maxManifestBytes,
            timeoutInterval: 8,
            shortCircuitDirectMedia: false
        ),
              (200..<300).contains(result.response.statusCode)
        else {
            return []
        }

        let text = String(data: result.data, encoding: .utf8) ?? String(data: result.data, encoding: .isoLatin1) ?? ""
        return WebMediaNativeParser.parseHLSPlaylist(
            content: text,
            playlistURL: result.response.url ?? url,
            headers: headers,
            title: title
        )
    }

    private static func expandDASH(url: URL, headers: [String: String], title: String) async -> [WebMediaFormat] {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 8
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }

        guard let result = try? await WebMediaBoundedFetcher.fetch(
            request: req,
            maxBytes: maxManifestBytes,
            timeoutInterval: 8,
            shortCircuitDirectMedia: false
        ),
              (200..<300).contains(result.response.statusCode)
        else {
            return []
        }

        let text = String(data: result.data, encoding: .utf8) ?? String(data: result.data, encoding: .isoLatin1) ?? ""
        return WebMediaNativeParser.parseDASHManifest(
            content: text,
            manifestURL: result.response.url ?? url,
            headers: headers,
            title: title
        )
    }

    private static func probeHEAD(url: URL, headers: [String: String]) async -> HeadProbeInfo? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 5
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 4
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }

        guard let (_, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<400).contains(http.statusCode)
        else {
            return nil
        }

        let length: Int64?
        if http.expectedContentLength > 0 {
            length = http.expectedContentLength
        } else if let headerLen = http.value(forHTTPHeaderField: "Content-Length"),
                  let parsed = Int64(headerLen.trimmingCharacters(in: .whitespacesAndNewlines)),
                  parsed > 0 {
            length = parsed
        } else {
            length = nil
        }

        let mime = http.mimeType?.lowercased()
        return HeadProbeInfo(
            urlKey: url.absoluteString,
            contentLength: length,
            mimeType: (mime?.isEmpty == false) ? mime : nil
        )
    }

    private func decodeText(from data: Data) -> String {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }
}

private struct WebMediaParsedPage: Sendable {
    let title: String
    let thumbnailURL: URL?
    let durationSeconds: Double?
    let formats: [WebMediaFormat]
}

private enum WebMediaNativeParser {
    static func parseHTMLPage(
        html: String,
        pageURL: URL,
        headers: [String: String]
    ) -> WebMediaParsedPage {
        let title = extractTitle(from: html) ?? pageURL.host ?? "Web Media"
        let thumbnailURL = extractThumbnail(from: html, pageURL: pageURL)
        var formats: [WebMediaFormat] = []
        var durationSeconds: Double?

        // 1. HTML <video>, <audio>, <source> tags
        formats.append(contentsOf: parseMediaTags(html: html, pageURL: pageURL, headers: headers, title: title))

        // 2. OpenGraph / Twitter meta tags
        formats.append(contentsOf: parseMetaMediaTags(html: html, pageURL: pageURL, headers: headers, title: title))

        // 3. JSON-LD <script type="application/ld+json">
        let ldJSON = parseJSONLDBlocks(html: html, pageURL: pageURL, headers: headers, title: title)
        formats.append(contentsOf: ldJSON.formats)
        if durationSeconds == nil {
            durationSeconds = ldJSON.durationSeconds
        }

        // 4. Inline <script> & embedded JSON/JS source objects + direct URL scan
        formats.append(contentsOf: parseEmbeddedURLs(html: html, pageURL: pageURL, headers: headers, title: title))

        return WebMediaParsedPage(
            title: title,
            thumbnailURL: thumbnailURL,
            durationSeconds: durationSeconds,
            formats: WebMediaHelpers.deduplicateAndSort(formats)
        )
    }

    private static func extractTitle(from html: String) -> String? {
        if let og = extractMetaContent(html: html, propertyNames: ["og:title", "twitter:title"]) {
            return WebMediaHelpers.decodeHTMLText(og)
        }
        if let match = firstRegexGroup(pattern: #"<title[^>]*>([\s\S]*?)</title>"#, in: html, group: 1) {
            let decoded = WebMediaHelpers.decodeHTMLText(match)
            if !decoded.isEmpty { return decoded }
        }
        return nil
    }

    private static func extractThumbnail(from html: String, pageURL: URL) -> URL? {
        if let og = extractMetaContent(html: html, propertyNames: ["og:image", "og:image:secure_url", "twitter:image"]),
           let url = WebMediaHelpers.resolveValidMediaURL(og, relativeTo: pageURL) {
            return url
        }
        if let poster = firstRegexGroup(pattern: #"<video[^>]*\bposter\s*=\s*["']([^"']+)["']"#, in: html, group: 1),
           let url = WebMediaHelpers.resolveValidMediaURL(poster, relativeTo: pageURL) {
            return url
        }
        return nil
    }

    private static func extractMetaContent(html: String, propertyNames: [String]) -> String? {
        let lowerNames = Set(propertyNames.map { $0.lowercased() })
        let metaTags = allRegexMatches(pattern: #"<meta\b[^>]*>"#, in: html, group: 0)
        for tag in metaTags {
            let attrs = parseHTMLAttributes(tag)
            let key = (attrs["property"] ?? attrs["name"] ?? "").lowercased()
            if lowerNames.contains(key), let content = attrs["content"], !content.isEmpty {
                return content
            }
        }
        return nil
    }

    private static func parseMediaTags(
        html: String,
        pageURL: URL,
        headers: [String: String],
        title: String
    ) -> [WebMediaFormat] {
        var results: [WebMediaFormat] = []
        let tagMatches = allRegexMatches(pattern: #"<(video|audio|source)\b[^>]*>"#, in: html, group: 0)
        let urlAttrKeys = ["src", "data-src", "data-video-src", "data-hls", "data-mp4", "data-stream", "data-url"]

        for (idx, tag) in tagMatches.enumerated() {
            let lowerTag = tag.lowercased()
            let isAudioTag = lowerTag.hasPrefix("<audio")
            let attrs = parseHTMLAttributes(tag)
            let mimeType = attrs["type"]
            let hintText = attrs["label"] ?? attrs["data-quality"] ?? attrs["quality"] ?? attrs["res"] ?? attrs["size"] ?? attrs["title"]
            let heightHint = WebMediaHelpers.parseHeightHint(hintText)

            for attrKey in urlAttrKeys {
                guard let rawValue = attrs[attrKey],
                      let url = WebMediaHelpers.resolveValidMediaURL(rawValue, relativeTo: pageURL)
                else {
                    continue
                }
                if let format = makeNativeFormat(
                    idPrefix: "tag-\(idx)-\(attrKey)",
                    url: url,
                    mimeType: mimeType,
                    title: title,
                    heightHint: heightHint,
                    width: nil,
                    filesizeBytes: nil,
                    note: hintText,
                    headers: headers,
                    forceAudio: isAudioTag,
                    engine: .nativeHTML
                ) {
                    results.append(format)
                }
            }
        }
        return results
    }

    private static func parseMetaMediaTags(
        html: String,
        pageURL: URL,
        headers: [String: String],
        title: String
    ) -> [WebMediaFormat] {
        var results: [WebMediaFormat] = []
        let videoKeys: Set<String> = ["og:video", "og:video:url", "og:video:secure_url", "twitter:player:stream"]
        let audioKeys: Set<String> = ["og:audio", "og:audio:url", "og:audio:secure_url"]
        let metaTags = allRegexMatches(pattern: #"<meta\b[^>]*>"#, in: html, group: 0)

        for (idx, tag) in metaTags.enumerated() {
            let attrs = parseHTMLAttributes(tag)
            let key = (attrs["property"] ?? attrs["name"] ?? "").lowercased()
            guard videoKeys.contains(key) || audioKeys.contains(key),
                  let rawURL = attrs["content"],
                  let url = WebMediaHelpers.resolveValidMediaURL(rawURL, relativeTo: pageURL)
            else {
                continue
            }

            if let format = makeNativeFormat(
                idPrefix: "meta-\(idx)",
                url: url,
                mimeType: nil,
                title: title,
                heightHint: nil,
                width: nil,
                filesizeBytes: nil,
                note: key,
                headers: headers,
                forceAudio: audioKeys.contains(key),
                engine: .nativeHTML
            ) {
                results.append(format)
            }
        }
        return results
    }

    private static func parseJSONLDBlocks(
        html: String,
        pageURL: URL,
        headers: [String: String],
        title: String
    ) -> (formats: [WebMediaFormat], durationSeconds: Double?) {
        var formats: [WebMediaFormat] = []
        var durationSeconds: Double?

        let blocks = allRegexMatches(
            pattern: #"<script[^>]*type\s*=\s*["']application/ld\+json["'][^>]*>([\s\S]*?)</script>"#,
            in: html,
            group: 1
        )

        func walk(_ node: Any, indexPath: String, inheritedTitle: String) {
            if let dict = node as? [String: Any] {
                let localTitle = WebMediaHelpers.parseString(dict["name"]) ?? inheritedTitle
                if durationSeconds == nil, let durStr = WebMediaHelpers.parseString(dict["duration"]) {
                    durationSeconds = parseISODuration(durStr)
                }
                let width = WebMediaHelpers.parseInt(dict["width"])
                let height = WebMediaHelpers.parseInt(dict["height"])
                let filesize = WebMediaHelpers.parseInt64(dict["contentSize"])

                for key in ["contentUrl", "embedUrl", "url"] {
                    if let urlStr = WebMediaHelpers.parseString(dict[key]),
                       let url = WebMediaHelpers.resolveValidMediaURL(urlStr, relativeTo: pageURL) {
                        let ext = WebMediaHelpers.inferExtension(from: url, fallback: "")
                        let isDirectMedia = WebMediaHelpers.mediaExtensions.contains(ext)
                            || key == "contentUrl"
                        if isDirectMedia,
                           let format = makeNativeFormat(
                               idPrefix: "ld-\(indexPath)-\(key)",
                               url: url,
                               mimeType: WebMediaHelpers.parseString(dict["encodingFormat"]),
                               title: localTitle,
                               heightHint: height,
                               width: width,
                               filesizeBytes: filesize,
                               note: "JSON-LD",
                               headers: headers,
                               forceAudio: false,
                               engine: .nativeHTML
                           ) {
                            formats.append(format)
                        }
                    }
                }

                for (k, v) in dict {
                    if v is [String: Any] || v is [Any] {
                        walk(v, indexPath: "\(indexPath).\(k)", inheritedTitle: localTitle)
                    }
                }
            } else if let array = node as? [Any] {
                for (i, item) in array.enumerated() {
                    walk(item, indexPath: "\(indexPath)[\(i)]", inheritedTitle: inheritedTitle)
                }
            }
        }

        for (idx, block) in blocks.enumerated() {
            let trimmed = block.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = trimmed.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data)
            else {
                continue
            }
            walk(json, indexPath: "\(idx)", inheritedTitle: title)
        }

        return (formats, durationSeconds)
    }

    private static func parseEmbeddedURLs(
        html: String,
        pageURL: URL,
        headers: [String: String],
        title: String
    ) -> [WebMediaFormat] {
        var results: [WebMediaFormat] = []
        let unescaped = WebMediaHelpers.unescapeEmbeddedURLString(html)

        // Structured JS/JSON key-value source scan with nearby quality label hints
        let kvPattern = #"(?i)["']?(?:file|src|url|hls|mp4|m3u8|mpd|playUrl|play_url|video_url|videoUrl|contentUrl|playbackUrl|streamUrl|stream_url|mediaUrl|media_url|manifestUrl|manifest_url)["']?\s*[:=]\s*["']((?:https?:)?//[^"'<>\s]+|\/[^"'<>\s]+\.(?:m3u8|mpd|mp4|m4v|mov|webm|mkv|m4a|mp3|aac|opus)(?:\?[^"'<>\s]*)?)["']"#
        if let kvRegex = try? NSRegularExpression(pattern: kvPattern) {
            let nsRange = NSRange(unescaped.startIndex..., in: unescaped)
            let matches = kvRegex.matches(in: unescaped, range: nsRange)
            for (idx, match) in matches.prefix(80).enumerated() {
                guard let urlRange = Range(match.range(at: 1), in: unescaped) else { continue }
                let rawURL = String(unescaped[urlRange])
                guard let url = WebMediaHelpers.resolveValidMediaURL(rawURL, relativeTo: pageURL) else {
                    continue
                }
                let ext = WebMediaHelpers.inferExtension(from: url, fallback: "")
                guard WebMediaHelpers.mediaExtensions.contains(ext) && !WebMediaHelpers.imageExtensions.contains(ext) else {
                    continue
                }

                // Look at ±140 characters around the match for quality / label metadata.
                let fullStart = max(0, match.range.location - 140)
                let fullEnd = min(nsRange.length, match.range.location + match.range.length + 140)
                let contextRange = NSRange(location: fullStart, length: fullEnd - fullStart)
                let contextText: String
                if let swiftContext = Range(contextRange, in: unescaped) {
                    contextText = String(unescaped[swiftContext])
                } else {
                    contextText = ""
                }
                let labelHint = firstRegexGroup(
                    pattern: #"(?i)["'](?:label|quality|res|resolution)["']\s*:\s*["']([^"']{1,24})["']"#,
                    in: contextText,
                    group: 1
                )
                let heightHint = WebMediaHelpers.parseHeightHint(labelHint)
                    ?? WebMediaHelpers.parseHeightHint(url.absoluteString)

                if let format = makeNativeFormat(
                    idPrefix: "json-\(idx)",
                    url: url,
                    mimeType: nil,
                    title: title,
                    heightHint: heightHint,
                    width: nil,
                    filesizeBytes: nil,
                    note: labelHint ?? "Embedded JSON",
                    headers: headers,
                    forceAudio: false,
                    engine: .nativeHTML
                ) {
                    results.append(format)
                }
            }
        }

        // Broad regex scan for direct absolute/protocol-relative media URLs
        let urlPattern = #"(?i)(?:https?:)?//[A-Za-z0-9._~:/?#\[\]@!$&'()*+,;=%-]+\.(?:m3u8|mpd|mp4|m4v|mov|webm|mkv|m4a|mp3|aac|opus)(?:\?[A-Za-z0-9._~:/?#\[\]@!$&'()*+,;=%-]*)?"#
        let foundURLs = allRegexMatches(pattern: urlPattern, in: unescaped, group: 0)
        for (idx, rawURL) in foundURLs.prefix(120).enumerated() {
            guard let url = WebMediaHelpers.resolveValidMediaURL(rawURL, relativeTo: pageURL) else {
                continue
            }
            let heightHint = WebMediaHelpers.parseHeightHint(url.absoluteString)
            if let format = makeNativeFormat(
                idPrefix: "scan-\(idx)",
                url: url,
                mimeType: nil,
                title: title,
                heightHint: heightHint,
                width: nil,
                filesizeBytes: nil,
                note: nil,
                headers: headers,
                forceAudio: false,
                engine: .nativeHTML
            ) {
                results.append(format)
            }
        }

        return results
    }

    static func parseHLSPlaylist(
        content: String,
        playlistURL: URL,
        headers: [String: String],
        title: String
    ) -> [WebMediaFormat] {
        let lines = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        var variants: [WebMediaFormat] = []
        var pendingAttributes: [String: String]?

        for (idx, line) in lines.enumerated() {
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let rawAttrs = String(line.dropFirst("#EXT-X-STREAM-INF:".count))
                pendingAttributes = parseHLSAttributeList(rawAttrs)
                continue
            }
            if line.hasPrefix("#") {
                continue
            }
            if let attrs = pendingAttributes {
                pendingAttributes = nil
                guard let variantURL = WebMediaHelpers.resolveValidMediaURL(line, relativeTo: playlistURL) else {
                    continue
                }
                let dims = WebMediaHelpers.parseResolutionDimensions(attrs["RESOLUTION"])
                let bandwidthBps = WebMediaHelpers.parseDouble(attrs["BANDWIDTH"]) ?? WebMediaHelpers.parseDouble(attrs["AVERAGE-BANDWIDTH"])
                let bitrateKbps = bandwidthBps.map { $0 / 1000.0 }
                let fps = WebMediaHelpers.parseDouble(attrs["FRAME-RATE"])
                let codecs = attrs["CODECS"]
                let name = attrs["NAME"]

                let qualityLabel: String
                if let h = dims.1, h > 0 {
                    qualityLabel = "\(h)p"
                } else if let name, !name.isEmpty {
                    qualityLabel = name
                } else if let kbps = bitrateKbps, kbps > 0 {
                    qualityLabel = "\(Int(kbps.rounded())) kbps"
                } else {
                    qualityLabel = "HLS Variant"
                }

                variants.append(WebMediaFormat(
                    id: "hls-var-\(idx)-\(variantURL.absoluteString.hashValue)",
                    formatID: dims.1.map { "\($0)p" } ?? "hls-\(idx)",
                    title: title,
                    url: variantURL,
                    ext: "m3u8",
                    kind: .hlsStream,
                    qualityLabel: qualityLabel,
                    width: dims.0,
                    height: dims.1,
                    fps: fps,
                    bitrateKbps: bitrateKbps,
                    filesizeBytes: nil,
                    videoCodec: codecs,
                    audioCodec: nil,
                    mimeType: "application/vnd.apple.mpegurl",
                    formatNote: "HLS Variant",
                    requestHeaders: headers,
                    sourceEngine: .nativeHLS
                ))
            }
        }

        if variants.isEmpty && content.contains("#EXTINF:") {
            variants.append(WebMediaFormat(
                id: "hls-single-\(playlistURL.absoluteString.hashValue)",
                formatID: "hls-main",
                title: title,
                url: playlistURL,
                ext: "m3u8",
                kind: .hlsStream,
                qualityLabel: "HLS Stream",
                width: nil,
                height: WebMediaHelpers.parseHeightHint(playlistURL.absoluteString),
                fps: nil,
                bitrateKbps: nil,
                filesizeBytes: nil,
                videoCodec: nil,
                audioCodec: nil,
                mimeType: "application/vnd.apple.mpegurl",
                formatNote: "Media Playlist",
                requestHeaders: headers,
                sourceEngine: .nativeHLS
            ))
        }

        return variants
    }

    static func parseDASHManifest(
        content: String,
        manifestURL: URL,
        headers: [String: String],
        title: String
    ) -> [WebMediaFormat] {
        guard let data = content.data(using: .utf8) else { return [] }
        let delegate = DASHMPDXMLParserDelegate(
            manifestURL: manifestURL,
            headers: headers,
            title: title
        )
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        _ = parser.parse()

        var results = delegate.formats
        if results.isEmpty && content.contains("<MPD") {
            results.append(WebMediaFormat(
                id: "dash-root-\(manifestURL.absoluteString.hashValue)",
                formatID: "dash-mpd",
                title: title,
                url: manifestURL,
                ext: "mpd",
                kind: .dashManifest,
                qualityLabel: "DASH Manifest",
                width: nil,
                height: nil,
                fps: nil,
                bitrateKbps: nil,
                filesizeBytes: nil,
                videoCodec: nil,
                audioCodec: nil,
                mimeType: "application/dash+xml",
                formatNote: "Manifest .mpd (dùng Colab yt-dlp để ghép)",
                requestHeaders: headers,
                sourceEngine: .nativeDASH
            ))
        }
        return results
    }

    static func parseHLSAttributeList(_ raw: String) -> [String: String] {
        var result: [String: String] = [:]
        var key = ""
        var value = ""
        var readingKey = true
        var inQuotes = false

        for ch in raw {
            if ch == "\"" {
                inQuotes.toggle()
                continue
            }
            if readingKey {
                if ch == "=" {
                    readingKey = false
                } else if ch != " " && ch != "," {
                    key.append(ch)
                }
            } else {
                if ch == "," && !inQuotes {
                    let cleanKey = key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                    let cleanVal = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleanKey.isEmpty {
                        result[cleanKey] = cleanVal
                    }
                    key = ""
                    value = ""
                    readingKey = true
                } else {
                    value.append(ch)
                }
            }
        }

        let cleanKey = key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let cleanVal = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanKey.isEmpty {
            result[cleanKey] = cleanVal
        }
        return result
    }

    private static func makeNativeFormat(
        idPrefix: String,
        url: URL,
        mimeType: String?,
        title: String,
        heightHint: Int?,
        width: Int?,
        filesizeBytes: Int64?,
        note: String?,
        headers: [String: String],
        forceAudio: Bool,
        engine: WebMediaExtractionEngine
    ) -> WebMediaFormat? {
        let ext = WebMediaHelpers.inferExtension(from: url, mimeType: mimeType, fallback: forceAudio ? "m4a" : "mp4")
        let lowerMime = (mimeType ?? "").lowercased()
        let lowerURL = url.absoluteString.lowercased()

        let kind: WebMediaFormatKind
        let resolvedEngine: WebMediaExtractionEngine
        if ext == "m3u8" || lowerURL.contains(".m3u8") || lowerMime.contains("mpegurl") {
            kind = .hlsStream
            resolvedEngine = .nativeHLS
        } else if ext == "mpd" || lowerURL.contains(".mpd") || lowerMime.contains("dash+xml") {
            kind = .dashManifest
            resolvedEngine = .nativeDASH
        } else if forceAudio || WebMediaHelpers.audioExtensions.contains(ext) || lowerMime.hasPrefix("audio/") {
            kind = .audioOnly
            resolvedEngine = engine
        } else if WebMediaHelpers.imageExtensions.contains(ext) || lowerMime.hasPrefix("image/") {
            kind = .galleryImage
            resolvedEngine = engine
        } else {
            kind = .videoWithAudio
            resolvedEngine = engine
        }

        let qualityLabel: String
        if let heightHint, heightHint > 0 {
            qualityLabel = "\(heightHint)p"
        } else if let note, !note.isEmpty, note.count <= 24 {
            qualityLabel = note
        } else {
            qualityLabel = "\(kind.displayLabel) (\(ext.uppercased()))"
        }

        return WebMediaFormat(
            id: "\(idPrefix)-\(url.absoluteString.hashValue)",
            formatID: nil,
            title: title,
            url: url,
            ext: ext,
            kind: kind,
            qualityLabel: qualityLabel,
            width: width,
            height: heightHint,
            fps: nil,
            bitrateKbps: nil,
            filesizeBytes: filesizeBytes,
            videoCodec: nil,
            audioCodec: nil,
            mimeType: mimeType,
            formatNote: note,
            requestHeaders: headers,
            sourceEngine: resolvedEngine
        )
    }

    private static func parseHTMLAttributes(_ tag: String) -> [String: String] {
        var attrs: [String: String] = [:]
        guard let regex = try? NSRegularExpression(
            pattern: #"([A-Za-z0-9_:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))"#
        ) else {
            return attrs
        }
        let matches = regex.matches(in: tag, range: NSRange(tag.startIndex..., in: tag))
        for match in matches {
            guard let keyRange = Range(match.range(at: 1), in: tag) else { continue }
            let key = String(tag[keyRange]).lowercased()
            let valueRange = match.range(at: 2).location != NSNotFound
                ? match.range(at: 2)
                : (match.range(at: 3).location != NSNotFound ? match.range(at: 3) : match.range(at: 4))
            guard valueRange.location != NSNotFound, let swiftVal = Range(valueRange, in: tag) else { continue }
            attrs[key] = WebMediaHelpers.decodeHTMLText(String(tag[swiftVal]))
        }
        return attrs
    }

    private static func firstRegexGroup(pattern: String, in text: String, group: Int) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > group,
              let range = Range(match.range(at: group), in: text)
        else {
            return nil
        }
        return String(text[range])
    }

    private static func allRegexMatches(pattern: String, in text: String, group: Int) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard match.numberOfRanges > group,
                  let range = Range(match.range(at: group), in: text)
            else {
                return nil
            }
            return String(text[range])
        }
    }

    private static func parseISODuration(_ raw: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: #"^PT(?:(\d+)H)?(?:(\d+)M)?(?:(\d+(?:\.\d+)?)S)?$"#, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw))
        else {
            return nil
        }
        var total: Double = 0
        if match.range(at: 1).location != NSNotFound, let r = Range(match.range(at: 1), in: raw), let h = Double(raw[r]) {
            total += h * 3600
        }
        if match.range(at: 2).location != NSNotFound, let r = Range(match.range(at: 2), in: raw), let m = Double(raw[r]) {
            total += m * 60
        }
        if match.range(at: 3).location != NSNotFound, let r = Range(match.range(at: 3), in: raw), let s = Double(raw[r]) {
            total += s
        }
        return total > 0 ? total : nil
    }
}

private final class DASHMPDXMLParserDelegate: NSObject, XMLParserDelegate {
    let manifestURL: URL
    let headers: [String: String]
    let title: String
    var formats: [WebMediaFormat] = []

    private var elementStack: [String] = []
    private var mpdBaseURL: String?
    private var adaptationBaseURL: String?
    private var adaptationMimeType: String?
    private var adaptationContentType: String?
    private var adaptationHasSegmented = false
    private var currentRepAttrs: [String: String]?
    private var currentRepBaseURL: String?
    private var currentRepHasSegmented = false
    private var currentTextBuffer = ""
    private var repIndex = 0

    init(manifestURL: URL, headers: [String: String], title: String) {
        self.manifestURL = manifestURL
        self.headers = headers
        self.title = title
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = elementName.lowercased()
        elementStack.append(name)
        currentTextBuffer = ""

        switch name {
        case "adaptationset":
            adaptationBaseURL = nil
            adaptationMimeType = attributeDict["mimeType"]
            adaptationContentType = attributeDict["contentType"]
            adaptationHasSegmented = false
        case "representation":
            currentRepAttrs = attributeDict
            currentRepBaseURL = nil
            currentRepHasSegmented = false
        case "segmenttemplate", "segmentlist":
            if currentRepAttrs != nil {
                currentRepHasSegmented = true
            } else {
                adaptationHasSegmented = true
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentTextBuffer.append(string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let name = elementName.lowercased()
        let trimmed = currentTextBuffer.trimmingCharacters(in: .whitespacesAndNewlines)

        if name == "baseurl" && !trimmed.isEmpty {
            if elementStack.contains("representation") {
                currentRepBaseURL = trimmed
            } else if elementStack.contains("adaptationset") {
                adaptationBaseURL = trimmed
            } else {
                mpdBaseURL = trimmed
            }
        } else if name == "representation", let attrs = currentRepAttrs {
            emitRepresentation(attrs: attrs)
            currentRepAttrs = nil
            currentRepBaseURL = nil
            currentRepHasSegmented = false
        } else if name == "adaptationset" {
            adaptationBaseURL = nil
            adaptationMimeType = nil
            adaptationContentType = nil
            adaptationHasSegmented = false
        }

        if !elementStack.isEmpty {
            elementStack.removeLast()
        }
        currentTextBuffer = ""
    }

    private func emitRepresentation(attrs: [String: String]) {
        repIndex += 1
        let width = WebMediaHelpers.parseInt(attrs["width"])
        let height = WebMediaHelpers.parseInt(attrs["height"])
        let bandwidthBps = WebMediaHelpers.parseDouble(attrs["bandwidth"])
        let bitrateKbps = bandwidthBps.map { $0 / 1000.0 }
        let codecs = attrs["codecs"]
        let mimeType = (attrs["mimeType"] ?? adaptationMimeType)?.lowercased()
        let isAudio = (adaptationContentType?.lowercased() == "audio")
            || (mimeType?.hasPrefix("audio/") == true)
        let isSegmented = currentRepHasSegmented || adaptationHasSegmented

        let resolvedURL: URL
        let ext: String
        let kind: WebMediaFormatKind
        let note: String?

        if !isSegmented, let repBase = currentRepBaseURL ?? adaptationBaseURL ?? mpdBaseURL {
            let parentBase = adaptationBaseURL
                .flatMap { WebMediaHelpers.resolveValidMediaURL($0, relativeTo: manifestURL) }
                ?? mpdBaseURL.flatMap { WebMediaHelpers.resolveValidMediaURL($0, relativeTo: manifestURL) }
                ?? manifestURL
            if let direct = WebMediaHelpers.resolveValidMediaURL(repBase, relativeTo: parentBase),
               direct != manifestURL {
                resolvedURL = direct
                ext = WebMediaHelpers.inferExtension(from: direct, mimeType: mimeType, fallback: isAudio ? "m4a" : "mp4")
                kind = isAudio ? .audioOnly : .videoOnly
                note = "DASH Direct Track"
            } else {
                resolvedURL = manifestURL
                ext = "mpd"
                kind = .dashManifest
                note = "DASH Manifest (dùng Colab yt-dlp để ghép)"
            }
        } else {
            resolvedURL = manifestURL
            ext = "mpd"
            kind = .dashManifest
            note = "DASH Segmented (dùng Colab yt-dlp để ghép)"
        }

        let qualityLabel: String
        if let height, height > 0 {
            qualityLabel = isAudio ? "Audio \(height)p" : "\(height)p"
        } else if isAudio, let bitrateKbps, bitrateKbps > 0 {
            qualityLabel = "\(Int(bitrateKbps.rounded())) kbps"
        } else if let bitrateKbps, bitrateKbps > 0 {
            qualityLabel = "DASH \(Int(bitrateKbps.rounded())) kbps"
        } else {
            qualityLabel = isAudio ? "DASH Audio" : "DASH Video"
        }

        formats.append(WebMediaFormat(
            id: "dash-\(repIndex)-\(resolvedURL.absoluteString.hashValue)",
            formatID: attrs["id"] ?? "rep-\(repIndex)",
            title: title,
            url: resolvedURL,
            ext: ext,
            kind: kind,
            qualityLabel: qualityLabel,
            width: width,
            height: height,
            fps: WebMediaHelpers.parseDouble(attrs["frameRate"]),
            bitrateKbps: bitrateKbps,
            filesizeBytes: nil,
            videoCodec: isAudio ? nil : codecs,
            audioCodec: isAudio ? codecs : nil,
            mimeType: mimeType,
            formatNote: note,
            requestHeaders: headers,
            sourceEngine: .nativeDASH
        ))
    }
}

// MARK: - Direct File Download Coordinator (URLSessionDownloadDelegate)

private final class WebMediaDirectDownloadCoordinator: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    struct Callbacks: Sendable {
        let onProgress: @Sendable (UUID, Int64, Int64, Double) -> Void
        let onComplete: @Sendable (UUID, Result<URL, Error>) -> Void
    }

    private struct ActiveState {
        let id: UUID
        let targetFileName: String
        var lastSampleDate: Date
        var lastSampleBytes: Int64
        var speedBytesPerSecond: Double
    }

    private let lock = NSLock()
    private var statesByTaskID: [Int: ActiveState] = [:]
    private var taskByDownloadID: [UUID: URLSessionDownloadTask] = [:]
    private var session: URLSession?
    private let callbacks: Callbacks

    init(callbacks: Callbacks) {
        self.callbacks = callbacks
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60
        config.waitsForConnectivity = true
        config.httpMaximumConnectionsPerHost = 6
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func start(id: UUID, format: WebMediaFormat, fileName: String) {
        guard let session else {
            callbacks.onComplete(id, .failure(WebMediaExtractorError.downloadFailed("Phiên tải không sẵn sàng.")))
            return
        }

        var request = URLRequest(url: format.url)
        request.httpMethod = "GET"
        for (key, value) in format.requestHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let task = session.downloadTask(with: request)
        lock.lock()
        statesByTaskID[task.taskIdentifier] = ActiveState(
            id: id,
            targetFileName: fileName,
            lastSampleDate: Date(),
            lastSampleBytes: 0,
            speedBytesPerSecond: 0
        )
        taskByDownloadID[id] = task
        lock.unlock()
        task.resume()
    }

    func cancel(id: UUID) {
        lock.lock()
        let task = taskByDownloadID[id]
        lock.unlock()
        task?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        lock.lock()
        guard var state = statesByTaskID[downloadTask.taskIdentifier] else {
            lock.unlock()
            return
        }
        let now = Date()
        let elapsed = now.timeIntervalSince(state.lastSampleDate)
        if elapsed >= 0.4 {
            let delta = max(0, totalBytesWritten - state.lastSampleBytes)
            let instant = Double(delta) / elapsed
            state.speedBytesPerSecond = state.speedBytesPerSecond > 0
                ? (state.speedBytesPerSecond * 0.65 + instant * 0.35)
                : instant
            state.lastSampleDate = now
            state.lastSampleBytes = totalBytesWritten
            statesByTaskID[downloadTask.taskIdentifier] = state
        }
        let id = state.id
        let speed = state.speedBytesPerSecond
        lock.unlock()

        let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : 0
        callbacks.onProgress(id, totalBytesWritten, expected, speed)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        lock.lock()
        guard let state = statesByTaskID.removeValue(forKey: downloadTask.taskIdentifier) else {
            lock.unlock()
            return
        }
        taskByDownloadID.removeValue(forKey: state.id)
        lock.unlock()

        if let http = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            callbacks.onComplete(
                state.id,
                .failure(WebMediaExtractorError.downloadFailed("Máy chủ trả về HTTP \(http.statusCode)."))
            )
            return
        }

        // Move file synchronously before returning because iOS deletes `location` immediately on return.
        let fm = FileManager.default
        let documentsURL = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let destinationURL = WebMediaHelpers.makeUniqueFileURL(
            in: documentsURL,
            preferredFileName: state.targetFileName
        )

        do {
            try fm.createDirectory(at: documentsURL, withIntermediateDirectories: true)
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: location, to: destinationURL)
            callbacks.onComplete(state.id, .success(destinationURL))
        } catch {
            callbacks.onComplete(
                state.id,
                .failure(WebMediaExtractorError.downloadFailed("Không lưu được file vào Documents: \(error.localizedDescription)"))
            )
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard let state = statesByTaskID.removeValue(forKey: task.taskIdentifier) else {
            lock.unlock()
            return
        }
        taskByDownloadID.removeValue(forKey: state.id)
        lock.unlock()

        guard let error else { return }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            callbacks.onComplete(state.id, .failure(CancellationError()))
            return
        }
        callbacks.onComplete(state.id, .failure(WebMediaExtractorError.downloadFailed(error.localizedDescription)))
    }
}

// MARK: - Self-Contained Native HLS Segment Downloader

private enum WebMediaHLSDownloadRunner {
    private struct ByteRangeSpec: Sendable {
        let offset: Int64
        let length: Int64
        var headerValue: String { "bytes=\(offset)-\(offset + length - 1)" }
    }

    private struct EncryptionSpec: Sendable {
        let keyURL: URL
        let explicitIV: Data?
    }

    private struct SegmentSpec: Sendable {
        let index: Int
        let sequenceNumber: UInt64
        let url: URL
        let byteRange: ByteRangeSpec?
        let encryption: EncryptionSpec?
    }

    private struct InitSpec: Sendable {
        let url: URL
        let byteRange: ByteRangeSpec?
    }

    private struct MediaPlaylist: Sendable {
        let initSegment: InitSpec?
        let segments: [SegmentSpec]
    }

    static func download(
        format: WebMediaFormat,
        preferredFileName: String,
        onProgress: @escaping @Sendable (_ progress: Double, _ bytes: Int64, _ speed: Double, _ detail: String) -> Void,
        onMerging: @escaping @Sendable (_ detail: String) -> Void
    ) async throws -> URL {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let playlist = try await resolvePlaylist(
            url: format.url,
            headers: format.requestHeaders,
            session: session,
            depth: 0
        )

        guard !playlist.segments.isEmpty else {
            throw WebMediaExtractorError.downloadFailed("Không tìm thấy segment nào trong playlist HLS.")
        }

        // Fetch unique AES-128 keys upfront
        var keyCache: [URL: Data] = [:]
        for segment in playlist.segments {
            guard let keyURL = segment.encryption?.keyURL, keyCache[keyURL] == nil else {
                continue
            }
            let keyData = try await fetchData(from: keyURL, headers: format.requestHeaders, byteRange: nil, session: session)
            guard keyData.count == kCCKeySizeAES128 else {
                throw WebMediaExtractorError.downloadFailed("Khoá AES-128 không hợp lệ (\(keyData.count) byte).")
            }
            keyCache[keyURL] = keyData
        }

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
            .appendingPathComponent("WebMediaExtractorHLS", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let initPartURL = tempDir.appendingPathComponent("init.part")
        let hasInit = playlist.initSegment != nil
        if let initSeg = playlist.initSegment {
            let initData = try await fetchData(
                from: initSeg.url,
                headers: format.requestHeaders,
                byteRange: initSeg.byteRange,
                session: session
            )
            try initData.write(to: initPartURL, options: [.atomic])
        }

        let totalCount = playlist.segments.count
        var completedCount = 0
        var totalBytes: Int64 = 0
        var lastSampleDate = Date()
        var lastSampleBytes: Int64 = 0
        var rollingSpeed: Double = 0
        let maxWorkers = 6
        var nextIndex = 0
        let headers = format.requestHeaders
        let frozenKeyCache = keyCache

        try await withThrowingTaskGroup(of: (Int, Int64).self) { group in
            func enqueueNext() {
                guard nextIndex < totalCount else { return }
                let segment = playlist.segments[nextIndex]
                nextIndex += 1
                let destURL = tempDir.appendingPathComponent(String(format: "seg_%06d.part", segment.index))
                group.addTask {
                    try Task.checkCancellation()
                    let rawData = try await fetchSegmentWithRetry(
                        segment: segment,
                        headers: headers,
                        session: session
                    )
                    let finalData: Data
                    if let encryption = segment.encryption, let keyData = frozenKeyCache[encryption.keyURL] {
                        let ivData = encryption.explicitIV ?? makeSequenceIV(sequence: segment.sequenceNumber)
                        finalData = try decryptAES128(data: rawData, key: keyData, iv: ivData)
                    } else {
                        finalData = rawData
                    }
                    try finalData.write(to: destURL, options: [.atomic])
                    return (segment.index, Int64(finalData.count))
                }
            }

            for _ in 0..<min(maxWorkers, totalCount) {
                enqueueNext()
            }

            while let (_, byteCount) = try await group.next() {
                try Task.checkCancellation()
                completedCount += 1
                totalBytes += byteCount

                let now = Date()
                let elapsed = now.timeIntervalSince(lastSampleDate)
                if elapsed >= 0.35 || completedCount == totalCount {
                    let delta = max(0, totalBytes - lastSampleBytes)
                    let instant = elapsed > 0 ? Double(delta) / elapsed : 0
                    rollingSpeed = rollingSpeed > 0 ? (rollingSpeed * 0.65 + instant * 0.35) : instant
                    lastSampleDate = now
                    lastSampleBytes = totalBytes
                }

                let progress = Double(completedCount) / Double(totalCount)
                onProgress(
                    progress,
                    totalBytes,
                    rollingSpeed,
                    "Segment \(completedCount)/\(totalCount)"
                )
                enqueueNext()
            }
        }

        try Task.checkCancellation()
        onMerging("Đang ghép \(totalCount) segment...")

        let documentsURL = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let outputName: String
        let lowerName = preferredFileName.lowercased()
        if hasInit {
            outputName = lowerName.hasSuffix(".mp4") ? preferredFileName : "\(preferredFileName).mp4"
        } else {
            if lowerName.hasSuffix(".mp4") {
                outputName = String(preferredFileName.dropLast(4)) + ".ts"
            } else if lowerName.hasSuffix(".ts") {
                outputName = preferredFileName
            } else {
                outputName = "\(preferredFileName).ts"
            }
        }
        let destinationURL = WebMediaHelpers.makeUniqueFileURL(in: documentsURL, preferredFileName: outputName)
        guard fm.createFile(atPath: destinationURL.path, contents: nil) else {
            throw WebMediaExtractorError.downloadFailed("Không thể tạo file đầu ra trong Documents.")
        }

        let outputHandle = try FileHandle(forWritingTo: destinationURL)
        defer { try? outputHandle.close() }
        let chunkSize = 1_048_576

        func appendFile(_ partURL: URL) throws {
            let inputHandle = try FileHandle(forReadingFrom: partURL)
            defer { try? inputHandle.close() }
            while true {
                let done: Bool = try autoreleasepool {
                    let chunk = try inputHandle.read(upToCount: chunkSize) ?? Data()
                    if chunk.isEmpty { return true }
                    try outputHandle.write(contentsOf: chunk)
                    return false
                }
                if done { break }
            }
            try? fm.removeItem(at: partURL)
        }

        if hasInit && fm.fileExists(atPath: initPartURL.path) {
            try appendFile(initPartURL)
        }
        for index in 0..<totalCount {
            let partURL = tempDir.appendingPathComponent(String(format: "seg_%06d.part", index))
            guard fm.fileExists(atPath: partURL.path) else {
                throw WebMediaExtractorError.downloadFailed("Thiếu segment #\(index + 1) khi ghép file.")
            }
            try appendFile(partURL)
        }
        try outputHandle.synchronize()
        return destinationURL
    }

    private static func resolvePlaylist(
        url: URL,
        headers: [String: String],
        session: URLSession,
        depth: Int
    ) async throws -> MediaPlaylist {
        guard depth <= 4 else {
            throw WebMediaExtractorError.downloadFailed("Playlist HLS lồng nhau quá sâu.")
        }
        let data = try await fetchData(from: url, headers: headers, byteRange: nil, session: session)
        let content = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        let lines = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        // If master playlist, pick the highest-bandwidth variant.
        var bestVariantURL: URL?
        var bestBandwidth: Double = -1
        var pendingBandwidth: Double?

        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let attrs = WebMediaNativeParser.parseHLSAttributeList(
                    String(line.dropFirst("#EXT-X-STREAM-INF:".count))
                )
                pendingBandwidth = WebMediaHelpers.parseDouble(attrs["BANDWIDTH"])
                    ?? WebMediaHelpers.parseDouble(attrs["AVERAGE-BANDWIDTH"])
                    ?? 0
                continue
            }
            if line.isEmpty || line.hasPrefix("#") {
                continue
            }
            if let bw = pendingBandwidth {
                pendingBandwidth = nil
                if let candidateURL = WebMediaHelpers.resolveValidMediaURL(line, relativeTo: url),
                   bw >= bestBandwidth {
                    bestBandwidth = bw
                    bestVariantURL = candidateURL
                }
            }
        }

        if let bestVariantURL {
            return try await resolvePlaylist(
                url: bestVariantURL,
                headers: headers,
                session: session,
                depth: depth + 1
            )
        }

        // Parse media playlist
        var mediaSequence: UInt64 = 0
        var initSegment: InitSpec?
        var currentEncryption: EncryptionSpec?
        var pendingByteRange: ByteRangeSpec?
        var previousRangeEnd: Int64 = 0
        var segments: [SegmentSpec] = []
        var expectSegmentURI = false

        for line in lines {
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                let val = line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                mediaSequence = UInt64(val) ?? 0
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let attrs = WebMediaNativeParser.parseHLSAttributeList(String(line.dropFirst("#EXT-X-MAP:".count)))
                if let uri = attrs["URI"], let mapURL = WebMediaHelpers.resolveValidMediaURL(uri, relativeTo: url) {
                    let br = attrs["BYTERANGE"].flatMap { parseByteRange($0, previousEnd: 0) }
                    initSegment = InitSpec(url: mapURL, byteRange: br)
                }
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let attrs = WebMediaNativeParser.parseHLSAttributeList(String(line.dropFirst("#EXT-X-KEY:".count)))
                let method = (attrs["METHOD"] ?? "NONE").uppercased()
                if method == "NONE" {
                    currentEncryption = nil
                } else if method == "AES-128" {
                    guard let uri = attrs["URI"],
                          let keyURL = WebMediaHelpers.resolveValidMediaURL(uri, relativeTo: url)
                    else {
                        throw WebMediaExtractorError.downloadFailed("Không đọc được URL khoá AES-128.")
                    }
                    let explicitIV = attrs["IV"].flatMap { parseHexIV($0) }
                    currentEncryption = EncryptionSpec(keyURL: keyURL, explicitIV: explicitIV)
                } else {
                    throw WebMediaExtractorError.drmProtectedStream
                }
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                let raw = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
                if let br = parseByteRange(raw, previousEnd: previousRangeEnd) {
                    pendingByteRange = br
                    previousRangeEnd = br.offset + br.length
                }
            } else if line.hasPrefix("#EXTINF:") {
                expectSegmentURI = true
            } else if !line.hasPrefix("#") && expectSegmentURI {
                expectSegmentURI = false
                if let segURL = WebMediaHelpers.resolveValidMediaURL(line, relativeTo: url) {
                    let idx = segments.count
                    segments.append(SegmentSpec(
                        index: idx,
                        sequenceNumber: mediaSequence + UInt64(idx),
                        url: segURL,
                        byteRange: pendingByteRange,
                        encryption: currentEncryption
                    ))
                }
                pendingByteRange = nil
            }
        }

        return MediaPlaylist(initSegment: initSegment, segments: segments)
    }

    private static func fetchSegmentWithRetry(
        segment: SegmentSpec,
        headers: [String: String],
        session: URLSession
    ) async throws -> Data {
        var lastError: Error?
        for attempt in 0..<3 {
            try Task.checkCancellation()
            do {
                return try await fetchData(
                    from: segment.url,
                    headers: headers,
                    byteRange: segment.byteRange,
                    session: session
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if attempt < 2 {
                    try await Task.sleep(nanoseconds: UInt64(350_000_000 * (attempt + 1)))
                }
            }
        }
        throw lastError ?? WebMediaExtractorError.downloadFailed("Không tải được segment #\(segment.index + 1).")
    }

    private static func fetchData(
        from url: URL,
        headers: [String: String],
        byteRange: ByteRangeSpec?,
        session: URLSession
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if let byteRange {
            request.setValue(byteRange.headerValue, forHTTPHeaderField: "Range")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode)
        else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw WebMediaExtractorError.downloadFailed("HTTP \(code) khi tải \(url.lastPathComponent).")
        }
        return data
    }

    private static func parseByteRange(_ raw: String, previousEnd: Int64) -> ByteRangeSpec? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "@", maxSplits: 1)
        guard let lengthStr = parts.first, let length = Int64(lengthStr), length > 0 else {
            return nil
        }
        let offset: Int64
        if parts.count == 2, let explicit = Int64(parts[1]), explicit >= 0 {
            offset = explicit
        } else {
            offset = previousEnd
        }
        return ByteRangeSpec(offset: offset, length: length)
    }

    private static func parseHexIV(_ raw: String) -> Data? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleaned.hasPrefix("0x") {
            cleaned.removeFirst(2)
        }
        guard cleaned.count <= 32 else { return nil }
        while cleaned.count < 32 {
            cleaned = "0" + cleaned
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        var index = cleaned.startIndex
        for _ in 0..<16 {
            let nextIndex = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<nextIndex], radix: 16) else { return nil }
            bytes.append(byte)
            index = nextIndex
        }
        return Data(bytes)
    }

    private static func makeSequenceIV(sequence: UInt64) -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        var bigEndian = sequence.bigEndian
        withUnsafeBytes(of: &bigEndian) { rawBuffer in
            for i in 0..<8 {
                bytes[8 + i] = rawBuffer[i]
            }
        }
        return Data(bytes)
    }

    private static func decryptAES128(data: Data, key: Data, iv: Data) throws -> Data {
        let outputLength = data.count + kCCBlockSizeAES128
        var output = Data(count: outputLength)
        var numBytesDecrypted: size_t = 0

        let status = output.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { dataPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress, kCCKeySizeAES128,
                            ivPtr.baseAddress,
                            dataPtr.baseAddress, data.count,
                            outPtr.baseAddress, outputLength,
                            &numBytesDecrypted
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess else {
            throw WebMediaExtractorError.downloadFailed("Giải mã AES-128 thất bại (code \(status)).")
        }
        output.count = numBytesDecrypted
        return output
    }
}

// MARK: - WebMediaExtractorService

@MainActor
final class WebMediaExtractorService: ObservableObject {
    static let shared = WebMediaExtractorService()

    @Published var isExtracting: Bool = false
    @Published var extractionMode: WebMediaExtractionMode = .auto
    @Published var lastResult: WebMediaExtractionResult?
    @Published var extractionError: String?
    @Published private(set) var downloads: [WebMediaDownloadTaskItem] = []

    /// Optional hook invoked on `@MainActor` after a file is saved into `Documents/`.
    var onFileSaved: ((URL) -> Void)?

    private let backendClient = WebMediaBackendClient()
    private let nativeClient = WebMediaNativeClient()
    private var directCoordinator: WebMediaDirectDownloadCoordinator?
    private var hlsTasksByID: [UUID: Task<Void, Never>] = [:]
    private var lastSuggestedTitleByID: [UUID: String] = [:]

    var isColabServerConfigured: Bool {
        RemoteServerService.shared.hasConfiguredServer
    }

    var colabServerHost: String {
        RemoteServerService.shared.displayHost
    }

    init() {
        let callbacks = WebMediaDirectDownloadCoordinator.Callbacks(
            onProgress: { [weak self] id, written, expected, speed in
                Task { @MainActor in
                    self?.handleDirectProgress(id: id, written: written, expected: expected, speed: speed)
                }
            },
            onComplete: { [weak self] id, result in
                Task { @MainActor in
                    self?.handleDirectCompletion(id: id, result: result)
                }
            }
        )
        self.directCoordinator = WebMediaDirectDownloadCoordinator(callbacks: callbacks)
    }

    // MARK: - Extraction API

    func extract(_ request: WebMediaExtractionRequest) async throws -> WebMediaExtractionResult {
        let targetURL = try request.normalizedTargetURL()
        let resolvedHeaders = request.resolvedHTTPHeaders(defaultReferer: targetURL)
        let backendBaseURL = resolveBackendBaseURL(override: request.backendBaseURL)

        switch request.mode {
        case .native:
            return try await nativeClient.extract(
                targetURL: targetURL,
                headers: resolvedHeaders
            )

        case .backend:
            guard let backendBaseURL else {
                throw WebMediaExtractorError.missingBackendServer
            }
            return try await backendClient.extract(
                baseURL: backendBaseURL,
                endpointPath: request.backendEndpointPath,
                targetURL: targetURL,
                request: request,
                resolvedHeaders: resolvedHeaders
            )

        case .auto:
            guard let backendBaseURL else {
                return try await nativeClient.extract(
                    targetURL: targetURL,
                    headers: resolvedHeaders,
                    fallbackNotice: "Chưa cấu hình Colab Server — đã tự động dùng Native HTML/Stream Parser."
                )
            }

            do {
                return try await backendClient.extract(
                    baseURL: backendBaseURL,
                    endpointPath: request.backendEndpointPath,
                    targetURL: targetURL,
                    request: request,
                    resolvedHeaders: resolvedHeaders
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let reason = error.localizedDescription
                let notice = "Backend không khả dụng hoặc chưa hỗ trợ link này (\(reason)). Đã chuyển sang Native HTML/Stream Parser."
                return try await nativeClient.extract(
                    targetURL: targetURL,
                    headers: resolvedHeaders,
                    fallbackNotice: notice
                )
            }
        }
    }

    @discardableResult
    func extract(
        url: String,
        referer: String? = nil,
        userAgent: String? = nil,
        cookies: String? = nil,
        mode: WebMediaExtractionMode? = nil
    ) async -> WebMediaExtractionResult? {
        let effectiveMode = mode ?? extractionMode
        isExtracting = true
        extractionError = nil
        defer { isExtracting = false }

        let request = WebMediaExtractionRequest(
            url: url,
            referer: referer,
            userAgent: userAgent,
            cookies: cookies,
            mode: effectiveMode
        )

        do {
            let result = try await extract(request)
            lastResult = result
            extractionError = nil
            return result
        } catch is CancellationError {
            return nil
        } catch {
            extractionError = error.localizedDescription
            return nil
        }
    }

    // MARK: - Independent Download Controls

    func activeDownload(forFormatID formatID: String) -> WebMediaDownloadTaskItem? {
        downloads.first { $0.format.id == formatID && $0.phase.isActive }
    }

    @discardableResult
    func startDownload(for format: WebMediaFormat, suggestedTitle: String? = nil) -> UUID {
        let id = UUID()
        let fileName = format.suggestedFileName(fallbackTitle: suggestedTitle ?? lastResult?.title)
        let titleCache = suggestedTitle ?? lastResult?.title ?? ""
        lastSuggestedTitleByID[id] = titleCache

        guard format.isDirectNativeDownloadable else {
            let failedItem = WebMediaDownloadTaskItem(
                id: id,
                format: format,
                fileName: fileName,
                phase: .failed(message: "Manifest .mpd (DASH) cần Colab Server (yt-dlp/ffmpeg) để ghép audio + video."),
                progress: 0,
                downloadedBytes: 0,
                totalBytes: format.filesizeBytes ?? 0,
                speedBytesPerSecond: 0,
                statusDetail: "Cần Colab Server",
                startedAt: Date()
            )
            downloads.insert(failedItem, at: 0)
            return id
        }

        let item = WebMediaDownloadTaskItem(
            id: id,
            format: format,
            fileName: fileName,
            phase: .preparing,
            progress: 0,
            downloadedBytes: 0,
            totalBytes: format.filesizeBytes ?? 0,
            speedBytesPerSecond: 0,
            statusDetail: format.kind == .hlsStream ? "Đang đọc playlist HLS..." : "Đang kết nối...",
            startedAt: Date()
        )
        downloads.insert(item, at: 0)

        if format.kind == .hlsStream {
            let task = Task { [weak self] in
                do {
                    let savedURL = try await WebMediaHLSDownloadRunner.download(
                        format: format,
                        preferredFileName: fileName,
                        onProgress: { progress, bytes, speed, detail in
                            Task { @MainActor in
                                self?.handleHLSProgress(id: id, progress: progress, bytes: bytes, speed: speed, detail: detail)
                            }
                        },
                        onMerging: { detail in
                            Task { @MainActor in
                                self?.handleHLSMerging(id: id, detail: detail)
                            }
                        }
                    )
                    guard let self else { return }
                    self.hlsTasksByID.removeValue(forKey: id)
                    self.markDownloadCompleted(id: id, fileURL: savedURL)
                } catch is CancellationError {
                    guard let self else { return }
                    self.hlsTasksByID.removeValue(forKey: id)
                    self.markDownloadCancelled(id: id)
                } catch {
                    guard let self else { return }
                    self.hlsTasksByID.removeValue(forKey: id)
                    self.markDownloadFailed(id: id, message: error.localizedDescription)
                }
            }
            hlsTasksByID[id] = task
        } else {
            directCoordinator?.start(id: id, format: format, fileName: fileName)
        }

        return id
    }

    func cancelDownload(id: UUID) {
        if let hlsTask = hlsTasksByID.removeValue(forKey: id) {
            hlsTask.cancel()
        }
        directCoordinator?.cancel(id: id)
        markDownloadCancelled(id: id)
    }

    func retryDownload(id: UUID) {
        guard let existing = downloads.first(where: { $0.id == id }) else { return }
        let title = lastSuggestedTitleByID[id]
        removeDownload(id: id)
        startDownload(for: existing.format, suggestedTitle: title)
    }

    func removeDownload(id: UUID) {
        if let hlsTask = hlsTasksByID.removeValue(forKey: id) {
            hlsTask.cancel()
        }
        directCoordinator?.cancel(id: id)
        downloads.removeAll { $0.id == id }
        lastSuggestedTitleByID.removeValue(forKey: id)
    }

    func clearCompletedDownloads() {
        let terminalIDs = downloads.filter { $0.phase.isTerminal }.map(\.id)
        for id in terminalIDs {
            lastSuggestedTitleByID.removeValue(forKey: id)
        }
        downloads.removeAll { $0.phase.isTerminal }
    }

    // MARK: - Optional Colab Queue Handoff (Uses Unmodified RemoteServerService)

    func sendToColab(format: WebMediaFormat, suggestedTitle: String? = nil) async throws -> String {
        let mode = format.kind == .audioOnly ? "audio" : "video"
        let quality: String
        if let height = format.height {
            if height >= 1080 {
                quality = "1080p"
            } else if height >= 720 {
                quality = "720p"
            } else {
                quality = "best"
            }
        } else {
            quality = "best"
        }

        let fileName = format.suggestedFileName(fallbackTitle: suggestedTitle ?? lastResult?.title)
        return try await RemoteServerService.shared.sendDownload(
            url: format.url.absoluteString,
            filename: fileName,
            mode: mode,
            quality: quality,
            referer: format.requestHeaders["Referer"],
            userAgent: format.requestHeaders["User-Agent"]
        )
    }

    // MARK: - Internal State Updates

    private func resolveBackendBaseURL(override: String?) -> URL? {
        if let cleaned = WebMediaExtractionRequest.cleanedOptional(override) {
            let normalized = RemoteServerService.normalizeBaseURL(cleaned)
            guard let components = URLComponents(string: normalized),
                  let scheme = components.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = components.host,
                  !host.isEmpty
            else {
                return nil
            }
            return components.url
        }
        return try? RemoteServerService.shared.validatedBaseURL()
    }

    private func handleDirectProgress(id: UUID, written: Int64, expected: Int64, speed: Double) {
        guard let index = downloads.firstIndex(where: { $0.id == id }),
              downloads[index].phase.isActive
        else {
            return
        }

        downloads[index].phase = .downloading
        downloads[index].downloadedBytes = max(0, written)
        let effectiveTotal = expected > 0 ? expected : (downloads[index].totalBytes > 0 ? downloads[index].totalBytes : 0)
        downloads[index].totalBytes = effectiveTotal
        downloads[index].speedBytesPerSecond = max(0, speed)

        if effectiveTotal > 0 {
            downloads[index].progress = Double(written) / Double(effectiveTotal)
            downloads[index].statusDetail =
                "\(TeleGrabFormatters.formatBytes(written)) / \(TeleGrabFormatters.formatBytes(effectiveTotal))"
        } else {
            downloads[index].progress = 0
            downloads[index].statusDetail = TeleGrabFormatters.formatBytes(written)
        }
    }

    private func handleDirectCompletion(id: UUID, result: Result<URL, Error>) {
        switch result {
        case .success(let fileURL):
            markDownloadCompleted(id: id, fileURL: fileURL)
        case .failure(let error):
            if error is CancellationError {
                markDownloadCancelled(id: id)
            } else {
                markDownloadFailed(id: id, message: error.localizedDescription)
            }
        }
    }

    private func handleHLSProgress(id: UUID, progress: Double, bytes: Int64, speed: Double, detail: String) {
        guard let index = downloads.firstIndex(where: { $0.id == id }),
              downloads[index].phase.isActive
        else {
            return
        }
        downloads[index].phase = .downloading
        downloads[index].progress = progress
        downloads[index].downloadedBytes = bytes
        downloads[index].speedBytesPerSecond = speed
        downloads[index].statusDetail = detail
    }

    private func handleHLSMerging(id: UUID, detail: String) {
        guard let index = downloads.firstIndex(where: { $0.id == id }),
              downloads[index].phase.isActive
        else {
            return
        }
        downloads[index].phase = .merging
        downloads[index].progress = 0.99
        downloads[index].speedBytesPerSecond = 0
        downloads[index].statusDetail = detail
    }

    private func markDownloadCompleted(id: UUID, fileURL: URL) {
        guard let index = downloads.firstIndex(where: { $0.id == id }) else { return }
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value
            ?? downloads[index].downloadedBytes
        downloads[index].fileName = fileURL.lastPathComponent
        downloads[index].phase = .completed(fileURL: fileURL)
        downloads[index].progress = 1.0
        downloads[index].downloadedBytes = fileSize
        downloads[index].totalBytes = max(downloads[index].totalBytes, fileSize)
        downloads[index].speedBytesPerSecond = 0
        downloads[index].statusDetail = "Đã lưu: Documents/\(fileURL.lastPathComponent)"
        onFileSaved?(fileURL)
    }

    private func markDownloadFailed(id: UUID, message: String) {
        guard let index = downloads.firstIndex(where: { $0.id == id }),
              downloads[index].phase != .cancelled
        else {
            return
        }
        downloads[index].phase = .failed(message: message)
        downloads[index].speedBytesPerSecond = 0
        downloads[index].statusDetail = message
    }

    private func markDownloadCancelled(id: UUID) {
        guard let index = downloads.firstIndex(where: { $0.id == id }),
              downloads[index].phase.isActive
        else {
            return
        }
        downloads[index].phase = .cancelled
        downloads[index].speedBytesPerSecond = 0
        downloads[index].statusDetail = "Đã huỷ bởi người dùng"
    }
}
