//
//  RemoteServerService.swift
//  TeleGrab
//
//  Remote Colab server client (Cloudflare Tunnel HTTP API).
//

import Foundation
import SwiftUI

// MARK: - Selection Models

enum ColabDownloadMode: String, CaseIterable, Identifiable, Sendable {
    case video = "video"
    case audio = "audio"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .video:
            return "Video"
        case .audio:
            return "Audio"
        }
    }
}

enum ColabDownloadQuality: String, CaseIterable, Identifiable, Sendable {
    case best = "best"
    case p1080 = "1080p"
    case p720 = "720p"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .best:
            return "Best"
        case .p1080:
            return "1080p"
        case .p720:
            return "720p"
        }
    }
}

enum RemoteJobStatus: String, Equatable, Sendable {
    case queued
    case downloading
    case done
    case error
    case unknown

    init(rawStatus: String) {
        switch rawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "queued", "pending", "waiting":
            self = .queued
        case "downloading", "running", "processing", "in_progress":
            self = .downloading
        case "done", "completed", "complete", "finished", "success":
            self = .done
        case "error", "failed", "fail", "cancelled", "canceled":
            self = .error
        default:
            self = .unknown
        }
    }

    var badgeTitle: String {
        switch self {
        case .queued:
            return "queued"
        case .downloading:
            return "downloading"
        case .done:
            return "done"
        case .error:
            return "error"
        case .unknown:
            return "unknown"
        }
    }
}

enum ColabConnectionState: Equatable, Sendable {
    case idle
    case testing
    case connected
    case failed(String)
}

// MARK: - Remote Job Model

struct RemoteJob: Identifiable, Decodable, Equatable, Sendable {
    let id: String
    let url: String
    let filename: String
    let mode: String
    let quality: String
    let status: String
    let progress: Double
    let speed: String
    let log: String

    private enum CodingKeys: String, CodingKey {
        case id
        case url
        case filename
        case mode
        case quality
        case status
        case progress
        case speed
        case log
    }

    init(
        id: String,
        url: String,
        filename: String,
        mode: String,
        quality: String,
        status: String,
        progress: Double,
        speed: String,
        log: String
    ) {
        self.id = id
        self.url = url
        self.filename = filename
        self.mode = mode
        self.quality = quality
        self.status = status
        self.progress = progress
        self.speed = speed
        self.log = log
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        if let strID = try? container.decode(String.self, forKey: .id), !strID.isEmpty {
            self.id = strID
        } else if let intID = try? container.decode(Int.self, forKey: .id) {
            self.id = String(intID)
        } else {
            self.id = UUID().uuidString
        }

        self.url = (try? container.decodeIfPresent(String.self, forKey: .url)) ?? ""
        self.filename = (try? container.decodeIfPresent(String.self, forKey: .filename)) ?? ""
        self.mode = (try? container.decodeIfPresent(String.self, forKey: .mode)) ?? "video"
        self.quality = (try? container.decodeIfPresent(String.self, forKey: .quality)) ?? "best"
        self.status = (try? container.decodeIfPresent(String.self, forKey: .status)) ?? "queued"
        self.speed = (try? container.decodeIfPresent(String.self, forKey: .speed)) ?? ""

        if let doubleProgress = try? container.decode(Double.self, forKey: .progress) {
            self.progress = doubleProgress
        } else if let intProgress = try? container.decode(Int.self, forKey: .progress) {
            self.progress = Double(intProgress)
        } else if let strProgress = try? container.decode(String.self, forKey: .progress) {
            let cleaned = strProgress
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "%", with: "")
            self.progress = Double(cleaned) ?? 0
        } else {
            self.progress = 0
        }

        if let logString = try? container.decode(String.self, forKey: .log) {
            self.log = logString
        } else if let logArray = try? container.decode([String].self, forKey: .log) {
            self.log = logArray.joined(separator: "\n")
        } else {
            self.log = ""
        }
    }

    var normalizedStatus: RemoteJobStatus {
        RemoteJobStatus(rawStatus: status)
    }

    var clampedProgressPercent: Double {
        if normalizedStatus == .done && progress <= 0 {
            return 100
        }
        return min(100, max(0, progress.isFinite ? progress : 0))
    }

    var normalizedProgress: Double {
        clampedProgressPercent / 100.0
    }

    var percentText: String {
        "\(Int(clampedProgressPercent.rounded()))%"
    }

    var displayFilename: String {
        let trimmedName = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty {
            return trimmedName
        }
        if let parsedURL = URL(string: url),
           let lastComponent = parsedURL.pathComponents.last(where: { $0 != "/" && !$0.isEmpty }),
           !lastComponent.isEmpty {
            return lastComponent
        }
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedURL.isEmpty {
            return trimmedURL
        }
        return "Job \(id)"
    }

    var latestLogLine: String {
        log.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last(where: { !$0.isEmpty }) ?? ""
    }
}

// MARK: - Errors

enum RemoteServerError: LocalizedError, Equatable, Sendable {
    case missingServerURL
    case invalidServerURL
    case invalidDownloadURL
    case timedOut
    case cannotConnect
    case tunnelExpiredOrUnavailable(Int)
    case serverError(statusCode: Int, message: String?)
    case invalidResponse
    case networkError(String)

    var errorDescription: String? {
        switch self {
        case .missingServerURL:
            return "Colab server URL is not configured. Paste your Cloudflare tunnel URL in Settings first."
        case .invalidServerURL:
            return "Invalid Colab server URL. Enter a valid http:// or https:// URL (e.g. https://xxxx.trycloudflare.com)."
        case .invalidDownloadURL:
            return "Enter a valid http:// or https:// URL to send to the Colab server."
        case .timedOut:
            return "Request to Colab server timed out. Check if the Colab notebook is still running."
        case .cannotConnect:
            return "Cannot reach the Colab server. Verify your internet connection and that the tunnel link is still active."
        case .tunnelExpiredOrUnavailable(let code):
            return "Colab tunnel appears expired or unavailable (HTTP \(code)). Restart the tunnel and update the URL in Settings."
        case .serverError(let statusCode, let message):
            if let message, !message.isEmpty {
                return "Server error (HTTP \(statusCode)): \(message)"
            }
            return "Colab server returned an error (HTTP \(statusCode))."
        case .invalidResponse:
            return "Unexpected response from Colab server. Make sure the URL points to the TeleGrab Colab API."
        case .networkError(let detail):
            return detail.isEmpty ? "Network error while contacting Colab server." : detail
        }
    }

    var suggestsOpeningSettings: Bool {
        switch self {
        case .missingServerURL, .invalidServerURL, .tunnelExpiredOrUnavailable, .cannotConnect, .timedOut:
            return true
        case .invalidDownloadURL, .serverError, .invalidResponse, .networkError:
            return false
        }
    }
}

// MARK: - Request / Response Payloads

private struct RemoteDownloadPayload: Encodable, Sendable {
    let url: String
    let filename: String?
    let mode: String
    let quality: String
    let referer: String?
    let userAgent: String?

    enum CodingKeys: String, CodingKey {
        case url
        case filename
        case mode
        case quality
        case referer
        case userAgent = "user_agent"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(url, forKey: .url)
        try container.encode(filename, forKey: .filename)
        try container.encode(mode, forKey: .mode)
        try container.encode(quality, forKey: .quality)
        try container.encode(referer, forKey: .referer)
        try container.encode(userAgent, forKey: .userAgent)
    }
}

private struct PingResponse: Decodable {
    let status: String?
}

private struct StatusArrayResponse: Decodable {
    let jobs: [RemoteJob]
}

private struct StatusDictionaryResponse: Decodable {
    let jobs: [String: RemoteJob]
}

// MARK: - Off-Main-Thread HTTP Client

private struct RemoteServerHTTPClient: Sendable {
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config)
    }

    func ping(baseURL: URL) async throws {
        var request = URLRequest(url: endpointURL(baseURL: baseURL, path: "ping"))
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data = try await perform(request)
        guard let decoded = try? JSONDecoder().decode(PingResponse.self, from: data),
              decoded.status?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "ok"
        else {
            throw RemoteServerError.invalidResponse
        }
    }

    func sendDownload(baseURL: URL, payload: RemoteDownloadPayload) async throws -> String {
        var request = URLRequest(url: endpointURL(baseURL: baseURL, path: "download"))
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(payload)

        let data = try await perform(request)
        return Self.extractJobIdentifier(from: data)
    }

    func fetchStatus(baseURL: URL) async throws -> [RemoteJob] {
        var request = URLRequest(url: endpointURL(baseURL: baseURL, path: "status"))
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data = try await perform(request)
        let decoder = JSONDecoder()

        if let wrappedArray = try? decoder.decode(StatusArrayResponse.self, from: data) {
            return wrappedArray.jobs
        }
        if let wrappedDict = try? decoder.decode(StatusDictionaryResponse.self, from: data) {
            return wrappedDict.jobs.values.sorted { $0.id < $1.id }
        }
        if let bareArray = try? decoder.decode([RemoteJob].self, from: data) {
            return bareArray
        }
        throw RemoteServerError.invalidResponse
    }

    func clearCompleted(baseURL: URL) async throws {
        var request = URLRequest(url: endpointURL(baseURL: baseURL, path: "clear"))
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        _ = try await perform(request)
    }

    private func endpointURL(baseURL: URL, path: String) -> URL {
        baseURL.appendingPathComponent(path)
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let urlError as URLError {
            throw Self.mapURLError(urlError)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw RemoteServerError.networkError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw RemoteServerError.invalidResponse
        }

        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 502 || http.statusCode == 503 || http.statusCode == 504 || http.statusCode == 530 {
                throw RemoteServerError.tunnelExpiredOrUnavailable(http.statusCode)
            }
            let message = Self.extractErrorMessage(from: data)
            throw RemoteServerError.serverError(statusCode: http.statusCode, message: message)
        }

        return data
    }

    private static func mapURLError(_ error: URLError) -> Error {
        switch error.code {
        case .cancelled:
            return CancellationError()
        case .timedOut:
            return RemoteServerError.timedOut
        case .notConnectedToInternet,
             .networkConnectionLost,
             .cannotConnectToHost,
             .cannotFindHost,
             .dnsLookupFailed,
             .secureConnectionFailed,
             .serverCertificateHasBadDate,
             .serverCertificateUntrusted,
             .serverCertificateNotYetValid:
            return RemoteServerError.cannotConnect
        default:
            return RemoteServerError.networkError(error.localizedDescription)
        }
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["error", "detail", "message"] {
                if let text = json[key] as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        return trimmed
                    }
                }
            }
        }
        return nil
    }

    private static func extractJobIdentifier(from data: Data) -> String {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return "queued"
        }

        for key in ["job_id", "id", "message", "status"] {
            if let str = json[key] as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            } else if let num = json[key] as? NSNumber {
                return num.stringValue
            }
        }
        return "queued"
    }
}

// MARK: - RemoteServerService

@MainActor
final class RemoteServerService: ObservableObject {
    static let shared = RemoteServerService()

    @AppStorage("colabServerURL") var colabServerURL: String = ""
    @AppStorage("colabDownloadMode") var selectedModeRaw: String = ColabDownloadMode.video.rawValue
    @AppStorage("colabDownloadQuality") var selectedQualityRaw: String = ColabDownloadQuality.best.rawValue

    @Published var connectionState: ColabConnectionState = .idle
    @Published var lastConnectionError: String?

    private let httpClient = RemoteServerHTTPClient()

    private init() {
        let normalized = Self.normalizeBaseURL(colabServerURL)
        if colabServerURL != normalized {
            colabServerURL = normalized
        }
    }

    static func normalizeBaseURL(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var normalizedBaseURLString: String {
        Self.normalizeBaseURL(colabServerURL)
    }

    var hasConfiguredServer: Bool {
        (try? validatedBaseURL()) != nil
    }

    var displayHost: String {
        guard let url = try? validatedBaseURL(), let host = url.host, !host.isEmpty else {
            return "Not configured"
        }
        return host
    }

    var selectedMode: ColabDownloadMode {
        get {
            ColabDownloadMode(rawValue: selectedModeRaw) ?? .video
        }
        set {
            guard selectedModeRaw != newValue.rawValue else { return }
            objectWillChange.send()
            selectedModeRaw = newValue.rawValue
        }
    }

    var selectedQuality: ColabDownloadQuality {
        get {
            ColabDownloadQuality(rawValue: selectedQualityRaw) ?? .best
        }
        set {
            guard selectedQualityRaw != newValue.rawValue else { return }
            objectWillChange.send()
            selectedQualityRaw = newValue.rawValue
        }
    }

    func updateServerURL(_ raw: String) {
        let normalized = Self.normalizeBaseURL(raw)
        let changed = colabServerURL != normalized
        if changed {
            objectWillChange.send()
            colabServerURL = normalized
            connectionState = .idle
            lastConnectionError = nil
        }
    }

    func validatedBaseURL() throws -> URL {
        let normalized = normalizedBaseURLString
        guard !normalized.isEmpty else {
            throw RemoteServerError.missingServerURL
        }
        guard let components = URLComponents(string: normalized),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              let url = components.url
        else {
            throw RemoteServerError.invalidServerURL
        }
        return url
    }

    func pingServer() async -> Bool {
        let baseURL: URL
        do {
            baseURL = try validatedBaseURL()
        } catch {
            let message = error.localizedDescription
            connectionState = .failed(message)
            lastConnectionError = message
            return false
        }

        connectionState = .testing
        lastConnectionError = nil

        do {
            try await httpClient.ping(baseURL: baseURL)
            connectionState = .connected
            lastConnectionError = nil
            return true
        } catch is CancellationError {
            connectionState = .idle
            return false
        } catch {
            let message = error.localizedDescription
            connectionState = .failed(message)
            lastConnectionError = message
            return false
        }
    }

    func sendDownload(
        url: String,
        filename: String?,
        mode: String,
        quality: String,
        referer: String?,
        userAgent: String?
    ) async throws -> String {
        let baseURL = try validatedBaseURL()

        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty,
              let parsedURL = URL(string: trimmedURL),
              let scheme = parsedURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsedURL.host,
              !host.isEmpty
        else {
            throw RemoteServerError.invalidDownloadURL
        }

        let cleanOptional: (String?) -> String? = { value in
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }

        let payload = RemoteDownloadPayload(
            url: trimmedURL,
            filename: cleanOptional(filename),
            mode: mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            quality: quality.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            referer: cleanOptional(referer),
            userAgent: cleanOptional(userAgent)
        )

        return try await httpClient.sendDownload(baseURL: baseURL, payload: payload)
    }

    func fetchStatus() async throws -> [RemoteJob] {
        let baseURL = try validatedBaseURL()
        return try await httpClient.fetchStatus(baseURL: baseURL)
    }

    func clearCompleted() async throws {
        let baseURL = try validatedBaseURL()
        try await httpClient.clearCompleted(baseURL: baseURL)
    }
}
