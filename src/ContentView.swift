//
//  ContentView.swift
//  TeleGrab
//
//  Single-file standalone iOS 16+ SwiftUI app for downloading Telegram videos directly via TDLibKit.
//
//  Xcode Setup:
//  1. File -> Add Package Dependencies... -> https://github.com/Swiftgram/TDLibKit
//     Link the `TDLibKit` library product to your app target.
//  2. Replace your project's ContentView.swift with this file (and remove any separate *App.swift file
//     since `@main struct TeleGrabApp: App` is declared at the top of this file).
//  3. In your target's Info.plist (Custom iOS Target Properties), add:
//     - UIFileSharingEnabled = YES ("Application supports iTunes file sharing")
//     - LSSupportsOpeningDocumentsInPlace = YES ("Supports opening documents in place")
//     This exposes files saved into the root Documents directory directly in the iOS Files app.
//

import AVFoundation
import AVKit
import Foundation
import SwiftUI
import TDLibKit
import UIKit
import UniformTypeIdentifiers

// MARK: - App Entry Point

@main
struct TeleGrabApp: App {
    @StateObject private var manager = TeleGrabManager()
    @StateObject private var httpManager = MultiThreadDownloadManager()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(manager)
                .environmentObject(httpManager)
                .preferredColorScheme(.dark)
                .tint(TeleGrabTheme.accentBlue)
                .onChange(of: scenePhase) { newPhase in
                    if newPhase == .active {
                        manager.refreshCompletedFiles()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
                    manager.prepareForTermination()
                    httpManager.prepareForTermination()
                }
        }
    }
}

// MARK: - Errors

enum TeleGrabError: LocalizedError, Equatable {
    case notAuthorized
    case invalidCredentials
    case invalidLink
    case messageNotFound
    case noDownloadableMedia
    case fileMoveFailed(String)
    case tdlibError(String)

    var errorDescription: String? {
        switch self {
        case .notAuthorized:
            return "Please sign in to your Telegram account in Settings first."
        case .invalidCredentials:
            return "Enter a valid numeric API ID and API Hash in Settings."
        case .invalidLink:
            return "Unsupported or invalid link. Paste a t.me/<channel>/<id> or t.me/c/<chat_id>/<id> link."
        case .messageNotFound:
            return "Could not load that Telegram message. Ensure your account has access to the chat."
        case .noDownloadableMedia:
            return "This Telegram message does not contain a downloadable video or media file."
        case .fileMoveFailed(let reason):
            return "Downloaded file could not be saved to Documents: \(reason)"
        case .tdlibError(let message):
            return message
        }
    }

    static func describe(_ error: Swift.Error) -> String {
        if let tgError = error as? TeleGrabError {
            return tgError.localizedDescription
        }
        if let tdError = error as? TDLibKit.Error {
            return "\(tdError.message) (code \(tdError.code))"
        }
        return error.localizedDescription
    }
}

// MARK: - Telegram Link Parser

enum ParsedTelegramLink: Equatable {
    case publicChat(username: String, serverMessageId: Int64, tdMessageId: Int64, normalizedURL: String)
    case privateChannel(supergroupId: Int64, chatId: Int64, serverMessageId: Int64, tdMessageId: Int64, normalizedURL: String)
}

enum TelegramLinkParser {
    private static let supportedHosts: Set<String> = [
        "t.me",
        "www.t.me",
        "telegram.me",
        "www.telegram.me",
        "telegram.dog"
    ]

    private static let reservedPathSegments: Set<String> = [
        "c",
        "joinchat",
        "addstickers",
        "addemoji",
        "addtheme",
        "share",
        "iv",
        "proxy",
        "socks",
        "setlanguage",
        "login",
        "contact",
        "bg",
        "boost"
    ]

    static func parse(_ rawInput: String) throws -> ParsedTelegramLink {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw TeleGrabError.invalidLink
        }

        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard
            let components = URLComponents(string: withScheme),
            let host = components.host?.lowercased(),
            supportedHosts.contains(host)
        else {
            throw TeleGrabError.invalidLink
        }

        let pathSegments = components.path
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }

        guard !pathSegments.isEmpty else {
            throw TeleGrabError.invalidLink
        }

        // Private channel/supergroup links:
        // - https://t.me/c/<chat_id>/<msg_id>
        // - https://t.me/c/<chat_id>/<topic_id>/<msg_id>
        if pathSegments[0].lowercased() == "c" {
            guard pathSegments.count >= 3 else {
                throw TeleGrabError.invalidLink
            }
            let rawChatIdString = pathSegments[1]
            let rawMessageIdString = pathSegments[pathSegments.count - 1]

            guard
                !rawChatIdString.isEmpty,
                rawChatIdString.allSatisfy(\.isNumber),
                !rawMessageIdString.isEmpty,
                rawMessageIdString.allSatisfy(\.isNumber),
                let supergroupId = Int64(rawChatIdString),
                supergroupId > 0,
                let serverMessageId = Int64(rawMessageIdString),
                serverMessageId > 0,
                let chatId = Int64("-100\(rawChatIdString)")
            else {
                throw TeleGrabError.invalidLink
            }

            let tdMessageId = serverMessageId << 20
            let normalizedURL = "https://t.me/c/\(rawChatIdString)/\(rawMessageIdString)"
            return .privateChannel(
                supergroupId: supergroupId,
                chatId: chatId,
                serverMessageId: serverMessageId,
                tdMessageId: tdMessageId,
                normalizedURL: normalizedURL
            )
        }

        // Public channel/group links:
        // - https://t.me/<username>/<msg_id>
        // - https://t.me/s/<username>/<msg_id>
        // - https://t.me/<username>/<topic_id>/<msg_id>
        let effectiveSegments: [String]
        if pathSegments.count >= 3 && pathSegments[0].lowercased() == "s" {
            effectiveSegments = Array(pathSegments.dropFirst())
        } else {
            effectiveSegments = pathSegments
        }

        guard effectiveSegments.count >= 2 else {
            throw TeleGrabError.invalidLink
        }

        let username = effectiveSegments[0]
        let rawMessageIdString = effectiveSegments[effectiveSegments.count - 1]

        guard
            !username.isEmpty,
            !username.hasPrefix("+"),
            !reservedPathSegments.contains(username.lowercased()),
            !rawMessageIdString.isEmpty,
            rawMessageIdString.allSatisfy(\.isNumber),
            let serverMessageId = Int64(rawMessageIdString),
            serverMessageId > 0
        else {
            throw TeleGrabError.invalidLink
        }

        let tdMessageId = serverMessageId << 20
        let normalizedURL = "https://t.me/\(username)/\(rawMessageIdString)"
        return .publicChat(
            username: username,
            serverMessageId: serverMessageId,
            tdMessageId: tdMessageId,
            normalizedURL: normalizedURL
        )
    }
}

// MARK: - App State Models

enum AuthPhase: Equatable {
    case needsCredentials
    case initializing
    case waitPhoneNumber
    case waitCode(phoneHint: String)
    case waitPassword(passwordHint: String)
    case ready
    case loggingOut

    var isAuthorized: Bool {
        if case .ready = self { return true }
        return false
    }

    var statusTitle: String {
        switch self {
        case .needsCredentials:
            return "API Keys Needed"
        case .initializing:
            return "Connecting..."
        case .waitPhoneNumber:
            return "Enter Phone Number"
        case .waitCode:
            return "Enter Verification Code"
        case .waitPassword:
            return "2FA Password Required"
        case .ready:
            return "Connected"
        case .loggingOut:
            return "Resetting Session..."
        }
    }
}

struct ActiveDownload: Identifiable, Equatable {
    var id: Int { fileId }
    let fileId: Int
    var fileName: String
    var downloadedBytes: Int64
    var totalBytes: Int64
    var speedBytesPerSecond: Double
    var isPaused: Bool
    var lastSampleDate: Foundation.Date
    var lastSampleBytes: Int64

    var progress: Double {
        guard totalBytes > 0 else { return 0 }
        return min(max(Double(downloadedBytes) / Double(totalBytes), 0), 1)
    }

    var percentText: String {
        let clamped = min(100, max(0, Int((progress * 100).rounded())))
        return "\(clamped)%"
    }

    var detailText: String {
        let downloadedText = TeleGrabFormatters.formatBytes(downloadedBytes)
        let totalText = totalBytes > 0 ? TeleGrabFormatters.formatBytes(totalBytes) : "Unknown"
        if isPaused {
            return "Paused • \(downloadedText) / \(totalText)"
        }
        return "\(downloadedText) / \(totalText) • \(TeleGrabFormatters.formatSpeed(speedBytesPerSecond))"
    }
}

struct CompletedDownload: Identifiable, Equatable {
    var id: String { url.path }
    let url: URL
    let fileName: String
    let fileSize: Int64
    let fileExtension: String
    let modifiedDate: Foundation.Date
    let isVideo: Bool

    var metadataText: String {
        let sizeText = TeleGrabFormatters.formatBytes(fileSize)
        let typeText = fileExtension.isEmpty ? "FILE" : fileExtension.uppercased()
        return "\(sizeText) • \(typeText)"
    }
}

// MARK: - Formatting & Filename Helpers

enum TeleGrabFormatters {
    private static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "webm", "avi", "ts", "3gp"
    ]

    static func formatBytes(_ bytes: Int64, zeroAsGB: Bool = false) -> String {
        guard bytes > 0 else {
            return zeroAsGB ? "0.00 GB" : "0 MB"
        }

        let value = Double(bytes)
        if value >= 1_000_000_000 {
            return String(format: "%.2f GB", value / 1_000_000_000)
        } else if value >= 1_000_000 {
            let mb = value / 1_000_000
            if mb >= 100 {
                return String(format: "%.0f MB", mb)
            }
            return String(format: "%.1f MB", mb)
        } else if value >= 1_000 {
            return String(format: "%.0f KB", value / 1_000)
        } else {
            return "\(bytes) B"
        }
    }

    static func formatSpeed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond > 0 else {
            return "0.0 MB/s"
        }
        if bytesPerSecond >= 1_000_000 {
            return String(format: "%.1f MB/s", bytesPerSecond / 1_000_000)
        }
        let kbps = max(1, bytesPerSecond / 1_000)
        return String(format: "%.0f KB/s", kbps)
    }

    static func formatPhoneNumber(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let digits = trimmed.filter(\.isNumber)
        guard !digits.isEmpty else { return trimmed }

        if digits.count == 11 && digits.hasPrefix("1") {
            let areaStart = digits.index(digits.startIndex, offsetBy: 1)
            let areaEnd = digits.index(areaStart, offsetBy: 3)
            let prefixEnd = digits.index(areaEnd, offsetBy: 3)
            let area = digits[areaStart..<areaEnd]
            let prefix = digits[areaEnd..<prefixEnd]
            let line = digits[prefixEnd...]
            return "+1 (\(area)) \(prefix)-\(line)"
        }

        return "+\(digits)"
    }

    static func sanitizeFileName(_ rawName: String) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalidCharacters = CharacterSet(charactersIn: "/\\:\0\n\r\t")
        let parts = trimmed.components(separatedBy: invalidCharacters)
        var cleaned = parts.joined(separator: "_")
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func fileExtension(forMimeType mime: String) -> String? {
        let lower = mime.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "video/mp4": return "mp4"
        case "video/quicktime": return "mov"
        case "video/x-matroska": return "mkv"
        case "video/webm": return "webm"
        case "video/x-m4v": return "m4v"
        case "video/x-msvideo": return "avi"
        case "audio/mpeg": return "mp3"
        case "audio/mp4": return "m4a"
        default:
            if !lower.isEmpty, let ext = UTType(mimeType: lower)?.preferredFilenameExtension {
                return ext.lowercased()
            }
            return nil
        }
    }

    static func isVideoExtension(_ ext: String) -> Bool {
        videoExtensions.contains(ext.lowercased())
    }
}

// MARK: - TDLib Session & Download Manager

@MainActor
final class TeleGrabManager: ObservableObject {
    @AppStorage("telegrab_api_id") var storedApiId: Int = 0
    @AppStorage("telegrab_api_hash") var apiHash: String = ""

    var apiId: Int32 {
        get { Int32(clamping: storedApiId) }
        set { storedApiId = Int(newValue) }
    }

    var hasValidCredentials: Bool {
        apiId > 0 && !apiHash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @Published var authPhase: AuthPhase = .needsCredentials
    @Published var connectedPhoneNumber: String = ""
    @Published var authErrorMessage: String?
    @Published var isAuthBusy: Bool = false

    @Published var activeDownloads: [ActiveDownload] = []
    @Published var completedDownloads: [CompletedDownload] = []
    @Published var totalStorageBytes: Int64 = 0
    @Published var isResolvingLink: Bool = false
    @Published var downloadErrorMessage: String?

    private let clientManager = TDLibClientManager()
    private var client: TDLibClient?
    private var completedFileIds: Set<Int> = []
    private var pendingCustomNames: [Int: String] = [:]
    private var pendingPhoneNumber: String = ""
    private var isResettingSession: Bool = false
    private var didReceiveClosedState: Bool = false
    private var closedContinuation: CheckedContinuation<Void, Never>?

    var documentsDirectoryURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    var tdlibDirectoryURL: URL {
        documentsDirectoryURL.appendingPathComponent("tdlib", isDirectory: true)
    }

    var tdlibFilesDirectoryURL: URL {
        tdlibDirectoryURL.appendingPathComponent("files", isDirectory: true)
    }

    init() {
        refreshCompletedFiles()
        if hasValidCredentials {
            startClientIfNeeded()
        } else {
            authPhase = .needsCredentials
        }
    }

    func prepareForTermination() {
        clientManager.closeClients()
    }

    // MARK: - Client & Authorization Flow

    func startClientIfNeeded() {
        guard client == nil else { return }

        do {
            try FileManager.default.createDirectory(at: tdlibDirectoryURL, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: tdlibFilesDirectoryURL, withIntermediateDirectories: true)
        } catch {
            authErrorMessage = "Failed to initialize TDLib storage: \(error.localizedDescription)"
            return
        }

        didReceiveClosedState = false
        authPhase = hasValidCredentials ? .initializing : .needsCredentials

        let newClient = clientManager.createClient { [weak self] data, tdClient in
            guard let update = try? tdClient.decoder.decode(Update.self, from: data) else {
                return
            }
            Task { @MainActor [weak self] in
                guard let self, self.client?.id == tdClient.id else { return }
                self.handleUpdate(update)
            }
        }
        self.client = newClient

        Task { [weak newClient] in
            try? await newClient?.setLogVerbosityLevel(newVerbosityLevel: 1)
        }
    }

    func saveCredentials(apiId: Int32, apiHash: String) {
        let cleanedHash = apiHash.trimmingCharacters(in: .whitespacesAndNewlines)
        guard apiId > 0, !cleanedHash.isEmpty else {
            authErrorMessage = TeleGrabError.invalidCredentials.localizedDescription
            return
        }

        self.apiId = apiId
        self.apiHash = cleanedHash
        self.authErrorMessage = nil
        objectWillChange.send()

        if client == nil {
            startClientIfNeeded()
        } else if authPhase == .needsCredentials || authPhase == .initializing {
            Task {
                await sendTdlibParameters()
            }
        }
    }

    private func sendTdlibParameters() async {
        guard let client else { return }
        guard hasValidCredentials else {
            authPhase = .needsCredentials
            return
        }

        do {
            try FileManager.default.createDirectory(at: tdlibDirectoryURL, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: tdlibFilesDirectoryURL, withIntermediateDirectories: true)

            let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
            let deviceModel = UIDevice.current.model.isEmpty ? "iPhone" : UIDevice.current.model
            let systemLanguage = Locale.current.language.languageCode?.identifier ?? "en"
            let systemVersion = UIDevice.current.systemVersion

            try await client.setTdlibParameters(
                apiHash: apiHash.trimmingCharacters(in: .whitespacesAndNewlines),
                apiId: Int(apiId),
                applicationVersion: appVersion,
                databaseDirectory: tdlibDirectoryURL.path,
                databaseEncryptionKey: Data(),
                deviceModel: deviceModel,
                filesDirectory: tdlibFilesDirectoryURL.path,
                systemLanguageCode: systemLanguage,
                systemVersion: systemVersion,
                useChatInfoDatabase: true,
                useFileDatabase: true,
                useMessageDatabase: true,
                useSecretChats: false,
                useTestDc: false
            )
        } catch {
            authErrorMessage = TeleGrabError.describe(error)
        }
    }

    func submitPhoneNumber(_ rawPhone: String) async {
        guard let client else {
            authErrorMessage = TeleGrabError.invalidCredentials.localizedDescription
            return
        }
        let cleaned = rawPhone
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "(", with: "")
            .replacingOccurrences(of: ")", with: "")

        guard !cleaned.isEmpty else {
            authErrorMessage = "Enter a valid phone number including country code (e.g. +14158904312)."
            return
        }

        isAuthBusy = true
        authErrorMessage = nil
        pendingPhoneNumber = cleaned
        defer { isAuthBusy = false }

        do {
            try await client.setAuthenticationPhoneNumber(
                phoneNumber: cleaned,
                settings: nil
            )
        } catch {
            authErrorMessage = TeleGrabError.describe(error)
        }
    }

    func submitAuthCode(_ rawCode: String) async {
        guard let client else { return }
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else {
            authErrorMessage = "Enter the verification code sent to your Telegram account."
            return
        }

        isAuthBusy = true
        authErrorMessage = nil
        defer { isAuthBusy = false }

        do {
            try await client.checkAuthenticationCode(code: code)
        } catch {
            authErrorMessage = TeleGrabError.describe(error)
        }
    }

    func submitPassword(_ password: String) async {
        guard let client else { return }
        guard !password.isEmpty else {
            authErrorMessage = "Enter your two-step verification password."
            return
        }

        isAuthBusy = true
        authErrorMessage = nil
        defer { isAuthBusy = false }

        do {
            try await client.checkAuthenticationPassword(password: password)
        } catch {
            authErrorMessage = TeleGrabError.describe(error)
        }
    }

    func logOutAndResetSession() async {
        guard !isResettingSession else { return }
        isResettingSession = true
        isAuthBusy = true
        authErrorMessage = nil
        downloadErrorMessage = nil
        didReceiveClosedState = false
        authPhase = .loggingOut

        let downloadsToCancel = activeDownloads
        for item in downloadsToCancel {
            try? await client?.cancelDownloadFile(fileId: item.fileId, onlyIfPending: false)
        }
        activeDownloads.removeAll()
        completedFileIds.removeAll()
        pendingCustomNames.removeAll()

        if let activeClient = client {
            let needsWaitForClosed: Bool
            do {
                try await activeClient.logOut()
                needsWaitForClosed = true
            } catch {
                do {
                    try await activeClient.close()
                    needsWaitForClosed = true
                } catch {
                    needsWaitForClosed = false
                }
            }

            if needsWaitForClosed {
                await waitForClosedWithTimeout(seconds: 3.0)
            }
        }

        client = nil
        connectedPhoneNumber = ""
        pendingPhoneNumber = ""

        if FileManager.default.fileExists(atPath: tdlibDirectoryURL.path) {
            try? FileManager.default.removeItem(at: tdlibDirectoryURL)
        }

        isResettingSession = false
        isAuthBusy = false
        refreshCompletedFiles()

        if hasValidCredentials {
            startClientIfNeeded()
        } else {
            authPhase = .needsCredentials
        }
    }

    private func waitForClosedWithTimeout(seconds: Double) async {
        if didReceiveClosedState { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if self.didReceiveClosedState {
                continuation.resume()
                return
            }
            self.closedContinuation = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if let pending = self?.closedContinuation {
                    self?.closedContinuation = nil
                    pending.resume()
                }
            }
        }
    }

    // MARK: - TDLib Update Handling

    private func handleUpdate(_ update: Update) {
        switch update {
        case .updateAuthorizationState(let stateUpdate):
            handleAuthorizationState(stateUpdate.authorizationState)
        case .updateFile(let fileUpdate):
            handleFileUpdate(fileUpdate.file)
        default:
            break
        }
    }

    private func handleAuthorizationState(_ state: AuthorizationState) {
        switch state {
        case .authorizationStateWaitTdlibParameters:
            if hasValidCredentials {
                authPhase = .initializing
                Task {
                    await sendTdlibParameters()
                }
            } else {
                authPhase = .needsCredentials
            }

        case .authorizationStateWaitPhoneNumber:
            authPhase = .waitPhoneNumber
            connectedPhoneNumber = ""
            authErrorMessage = nil

        case .authorizationStateWaitCode:
            let formatted = TeleGrabFormatters.formatPhoneNumber(pendingPhoneNumber)
            authPhase = .waitCode(phoneHint: formatted)
            authErrorMessage = nil

        case .authorizationStateWaitPassword(let passwordState):
            authPhase = .waitPassword(passwordHint: passwordState.passwordHint)
            authErrorMessage = nil

        case .authorizationStateWaitOtherDeviceConfirmation:
            authPhase = .waitPhoneNumber
            authErrorMessage = "Phone number verification is required."

        case .authorizationStateWaitRegistration:
            authPhase = .waitPhoneNumber
            authErrorMessage = "This phone number is not registered on Telegram yet."

        case .authorizationStateWaitEmailAddress,
             .authorizationStateWaitEmailCode,
             .authorizationStateWaitPremiumPurchase:
            authErrorMessage = "Additional account verification is required by Telegram."

        case .authorizationStateReady:
            authPhase = .ready
            authErrorMessage = nil
            Task {
                await fetchConnectedUser()
            }

        case .authorizationStateLoggingOut,
             .authorizationStateClosing:
            authPhase = .loggingOut

        case .authorizationStateClosed:
            didReceiveClosedState = true
            if let pending = closedContinuation {
                closedContinuation = nil
                pending.resume()
            }
        }
    }

    private func fetchConnectedUser() async {
        guard let client else { return }
        do {
            let me = try await client.getMe()
            let formatted = TeleGrabFormatters.formatPhoneNumber(me.phoneNumber)
            connectedPhoneNumber = formatted.isEmpty ? "Connected" : formatted
        } catch {
            if !pendingPhoneNumber.isEmpty {
                connectedPhoneNumber = TeleGrabFormatters.formatPhoneNumber(pendingPhoneNumber)
            }
        }
    }

    // MARK: - Link Resolution & Download Control

    func startDownload(fromLink rawLink: String, customFileName: String) async {
        downloadErrorMessage = nil

        guard authPhase.isAuthorized, let client else {
            downloadErrorMessage = TeleGrabError.notAuthorized.localizedDescription
            return
        }

        let parsed: ParsedTelegramLink
        do {
            parsed = try TelegramLinkParser.parse(rawLink)
        } catch {
            downloadErrorMessage = TeleGrabError.describe(error)
            return
        }

        isResolvingLink = true
        defer { isResolvingLink = false }

        do {
            let message = try await resolveMessage(for: parsed, using: client)
            guard let media = extractDownloadableFile(from: message) else {
                throw TeleGrabError.noDownloadableMedia
            }

            let file = media.file
            let finalFileName = resolveTargetFileName(
                customInput: customFileName,
                originalName: media.fileName,
                mimeType: media.mimeType,
                fallbackId: message.id
            )

            // If a previously moved file still has a stale TDLib local record, reset TDLib's cache entry first.
            if file.local.isDownloadingCompleted,
               !file.local.path.isEmpty,
               !FileManager.default.fileExists(atPath: file.local.path) {
                try? await client.deleteFile(fileId: file.id)
            }

            completedFileIds.remove(file.id)
            pendingCustomNames[file.id] = finalFileName

            let totalBytes = max(file.size, file.expectedSize)
            if let index = activeDownloads.firstIndex(where: { $0.fileId == file.id }) {
                activeDownloads[index].fileName = finalFileName
                activeDownloads[index].isPaused = false
                activeDownloads[index].lastSampleDate = Foundation.Date()
                activeDownloads[index].lastSampleBytes = file.local.downloadedSize
            } else {
                let entry = ActiveDownload(
                    fileId: file.id,
                    fileName: finalFileName,
                    downloadedBytes: file.local.downloadedSize,
                    totalBytes: totalBytes,
                    speedBytesPerSecond: 0,
                    isPaused: false,
                    lastSampleDate: Foundation.Date(),
                    lastSampleBytes: file.local.downloadedSize
                )
                activeDownloads.insert(entry, at: 0)
            }

            let initialFile = try await client.downloadFile(
                fileId: file.id,
                limit: 0,
                offset: 0,
                priority: 32,
                synchronous: false
            )
            handleFileUpdate(initialFile)
        } catch {
            downloadErrorMessage = TeleGrabError.describe(error)
        }
    }

    private func resolveMessage(for link: ParsedTelegramLink, using client: TDLibClient) async throws -> Message {
        switch link {
        case .publicChat(let username, _, let tdMessageId, let normalizedURL):
            do {
                let chat = try await client.searchPublicChat(username: username)
                return try await client.getMessage(chatId: chat.id, messageId: tdMessageId)
            } catch {
                if let info = try? await client.getMessageLinkInfo(url: normalizedURL) {
                    if let message = info.message {
                        return message
                    }
                    if info.chatId != 0 {
                        return try await client.getMessage(chatId: info.chatId, messageId: tdMessageId)
                    }
                }
                throw error
            }

        case .privateChannel(let supergroupId, let chatId, _, let tdMessageId, let normalizedURL):
            // Ensure TDLib knows about the supergroup/channel chat before calling getMessage.
            _ = try? await client.createSupergroupChat(force: false, supergroupId: supergroupId)
            if (try? await client.getChat(chatId: chatId)) == nil {
                _ = try? await client.loadChats(chatList: .chatListMain, limit: 100)
            }

            do {
                return try await client.getMessage(chatId: chatId, messageId: tdMessageId)
            } catch {
                if let info = try? await client.getMessageLinkInfo(url: normalizedURL) {
                    if let message = info.message {
                        return message
                    }
                    if info.chatId != 0 {
                        return try await client.getMessage(chatId: info.chatId, messageId: tdMessageId)
                    }
                }
                throw error
            }
        }
    }

    private func extractDownloadableFile(from message: Message) -> (file: File, fileName: String, mimeType: String)? {
        switch message.content {
        case .messageVideo(let videoMsg):
            return (videoMsg.video.video, videoMsg.video.fileName, videoMsg.video.mimeType)
        case .messageDocument(let docMsg):
            return (docMsg.document.document, docMsg.document.fileName, docMsg.document.mimeType)
        case .messageAnimation(let animMsg):
            return (animMsg.animation.animation, animMsg.animation.fileName, animMsg.animation.mimeType)
        case .messageVideoNote(let noteMsg):
            return (noteMsg.videoNote.video, "video_note_\(message.id).mp4", "video/mp4")
        case .messageAudio(let audioMsg):
            return (audioMsg.audio.audio, audioMsg.audio.fileName, audioMsg.audio.mimeType)
        default:
            return nil
        }
    }

    private func resolveTargetFileName(
        customInput: String,
        originalName: String,
        mimeType: String,
        fallbackId: Int64
    ) -> String {
        let sanitizedOriginal = TeleGrabFormatters.sanitizeFileName(originalName)
        let originalExt = (sanitizedOriginal as NSString).pathExtension
        let inferredExt = !originalExt.isEmpty
            ? originalExt
            : (TeleGrabFormatters.fileExtension(forMimeType: mimeType) ?? "mp4")

        let sanitizedCustom = TeleGrabFormatters.sanitizeFileName(customInput)
        if !sanitizedCustom.isEmpty {
            let customExt = (sanitizedCustom as NSString).pathExtension
            if customExt.isEmpty && !inferredExt.isEmpty {
                return "\(sanitizedCustom).\(inferredExt)"
            }
            return sanitizedCustom
        }

        if !sanitizedOriginal.isEmpty {
            if originalExt.isEmpty && !inferredExt.isEmpty {
                return "\(sanitizedOriginal).\(inferredExt)"
            }
            return sanitizedOriginal
        }

        return "telegram_video_\(fallbackId).\(inferredExt)"
    }

    private func handleFileUpdate(_ file: File) {
        guard let index = activeDownloads.firstIndex(where: { $0.fileId == file.id }) else {
            return
        }

        let now = Foundation.Date()
        var entry = activeDownloads[index]
        let downloaded = file.local.downloadedSize
        let total = max(file.size, file.expectedSize)

        entry.downloadedBytes = downloaded
        if total > 0 {
            entry.totalBytes = total
        }

        if entry.isPaused {
            entry.speedBytesPerSecond = 0
            entry.lastSampleDate = now
            entry.lastSampleBytes = downloaded
        } else {
            let elapsed = now.timeIntervalSince(entry.lastSampleDate)
            if elapsed >= 0.25 {
                let deltaBytes = max(0, downloaded - entry.lastSampleBytes)
                let instantSpeed = Double(deltaBytes) / elapsed
                if entry.speedBytesPerSecond > 0 {
                    entry.speedBytesPerSecond = (entry.speedBytesPerSecond * 0.65) + (instantSpeed * 0.35)
                } else {
                    entry.speedBytesPerSecond = instantSpeed
                }
                entry.lastSampleDate = now
                entry.lastSampleBytes = downloaded
            }
        }

        activeDownloads[index] = entry

        if file.local.isDownloadingCompleted && !file.local.path.isEmpty {
            guard !completedFileIds.contains(file.id) else { return }
            completedFileIds.insert(file.id)
            finalizeCompletedFile(file: file, targetFileName: pendingCustomNames[file.id] ?? entry.fileName)
        }
    }

    private func finalizeCompletedFile(file: File, targetFileName: String) {
        let sourceURL = URL(fileURLWithPath: file.local.path)
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            activeDownloads.removeAll { $0.fileId == file.id }
            pendingCustomNames.removeValue(forKey: file.id)
            downloadErrorMessage = TeleGrabError.fileMoveFailed("Temporary TDLib file was not found.").localizedDescription
            return
        }

        let destinationURL = uniqueDestinationURL(for: targetFileName)

        do {
            try FileManager.default.moveItem(at: sourceURL, to: destinationURL)
            try? FileManager.default.setAttributes(
                [.modificationDate: Foundation.Date()],
                ofItemAtPath: destinationURL.path
            )
            activeDownloads.removeAll { $0.fileId == file.id }
            pendingCustomNames.removeValue(forKey: file.id)
            refreshCompletedFiles()

            if let client {
                let fileId = file.id
                Task { [weak client] in
                    try? await client?.deleteFile(fileId: fileId)
                }
            }
        } catch {
            completedFileIds.remove(file.id)
            downloadErrorMessage = TeleGrabError.fileMoveFailed(error.localizedDescription).localizedDescription
        }
    }

    private func uniqueDestinationURL(for fileName: String) -> URL {
        let nsName = fileName as NSString
        let baseName = nsName.deletingPathExtension
        let ext = nsName.pathExtension

        var candidate = documentsDirectoryURL.appendingPathComponent(fileName)
        var counter = 1

        while FileManager.default.fileExists(atPath: candidate.path) {
            let nextName = ext.isEmpty ? "\(baseName) (\(counter))" : "\(baseName) (\(counter)).\(ext)"
            candidate = documentsDirectoryURL.appendingPathComponent(nextName)
            counter += 1
        }
        return candidate
    }

    func togglePause(fileId: Int) async {
        guard let client, let index = activeDownloads.firstIndex(where: { $0.fileId == fileId }) else {
            return
        }

        if activeDownloads[index].isPaused {
            activeDownloads[index].isPaused = false
            activeDownloads[index].lastSampleDate = Foundation.Date()
            activeDownloads[index].lastSampleBytes = activeDownloads[index].downloadedBytes
            do {
                let updated = try await client.downloadFile(
                    fileId: fileId,
                    limit: 0,
                    offset: 0,
                    priority: 32,
                    synchronous: false
                )
                handleFileUpdate(updated)
            } catch {
                downloadErrorMessage = TeleGrabError.describe(error)
            }
        } else {
            activeDownloads[index].isPaused = true
            activeDownloads[index].speedBytesPerSecond = 0
            try? await client.cancelDownloadFile(fileId: fileId, onlyIfPending: false)
        }
    }

    func cancelDownload(fileId: Int) async {
        if let client {
            try? await client.cancelDownloadFile(fileId: fileId, onlyIfPending: false)
            try? await client.deleteFile(fileId: fileId)
        }
        activeDownloads.removeAll { $0.fileId == fileId }
        pendingCustomNames.removeValue(forKey: fileId)
        completedFileIds.remove(fileId)
    }

    // MARK: - Files & Storage Management

    func refreshCompletedFiles() {
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: documentsDirectoryURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            completedDownloads = []
            totalStorageBytes = 0
            return
        }

        var loaded: [CompletedDownload] = []
        var totalBytes: Int64 = 0

        for url in items {
            if url.lastPathComponent == "tdlib" {
                continue
            }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isDirectory != true
            else {
                continue
            }

            let size = Int64(values.fileSize ?? 0)
            let modified = values.contentModificationDate ?? Foundation.Date.distantPast
            let ext = url.pathExtension.lowercased()

            totalBytes += size
            loaded.append(
                CompletedDownload(
                    url: url,
                    fileName: url.lastPathComponent,
                    fileSize: size,
                    fileExtension: ext,
                    modifiedDate: modified,
                    isVideo: TeleGrabFormatters.isVideoExtension(ext)
                )
            )
        }

        completedDownloads = loaded.sorted { $0.modifiedDate > $1.modifiedDate }
        totalStorageBytes = totalBytes
    }

    func deleteCompletedFile(_ item: CompletedDownload) {
        try? FileManager.default.removeItem(at: item.url)
        refreshCompletedFiles()
    }

    func clearAllDownloads() {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: documentsDirectoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            refreshCompletedFiles()
            return
        }

        for url in items where url.lastPathComponent != "tdlib" {
            try? FileManager.default.removeItem(at: url)
        }

        refreshCompletedFiles()
    }
}

// MARK: - URL Auto-Detection Router

enum DownloadLinkRoute: Equatable {
    case telegram(String)
    case http(URL)
    case invalid
}

enum DownloadURLRouter {
    private static let telegramHosts: Set<String> = [
        "t.me",
        "www.t.me",
        "telegram.me",
        "www.telegram.me",
        "telegram.dog",
        "www.telegram.dog"
    ]

    static func classify(_ rawInput: String) -> DownloadLinkRoute {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .invalid }

        // Check Telegram hosts first (supports scheme-less t.me/... like TelegramLinkParser)
        let tgCandidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        if let components = URLComponents(string: tgCandidate),
           let host = components.host?.lowercased(),
           telegramHosts.contains(host) {
            return .telegram(trimmed)
        }

        // Direct HTTP / HTTPS URL
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else {
            return .invalid
        }
        let resolvedURL: URL?
        if let direct = URL(string: trimmed) {
            resolvedURL = direct
        } else if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) {
            resolvedURL = URL(string: encoded)
        } else {
            resolvedURL = nil
        }

        guard let url = resolvedURL,
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host, !host.isEmpty
        else {
            return .invalid
        }
        return .http(url)
    }
}

// MARK: - Direct HTTP Multi-Thread Download Models

enum HTTPDownloadPhase: Equatable {
    case downloading
    case paused
    case assembling
}

struct HTTPActiveDownload: Identifiable, Equatable {
    let id: UUID
    let sourceURL: URL
    var fileName: String
    var downloadedBytes: Int64
    var totalBytes: Int64
    var speedBytesPerSecond: Double
    var phase: HTTPDownloadPhase
    var threadCount: Int
    var isRanged: Bool

    var isPaused: Bool {
        phase == .paused
    }

    var progress: Double {
        if phase == .assembling { return 0.99 }
        guard totalBytes > 0 else { return 0 }
        return min(max(Double(downloadedBytes) / Double(totalBytes), 0), 1)
    }

    var percentText: String {
        if phase == .assembling { return "99%" }
        guard totalBytes > 0 else { return "…" }
        let clamped = min(100, max(0, Int((progress * 100).rounded())))
        return "\(clamped)%"
    }

    var detailText: String {
        let downloadedText = TeleGrabFormatters.formatBytes(downloadedBytes)
        let totalText = totalBytes > 0 ? TeleGrabFormatters.formatBytes(totalBytes) : "Unknown"
        switch phase {
        case .paused:
            return "Paused • \(downloadedText) / \(totalText)"
        case .assembling:
            return "Assembling \(threadCount) chunks • \(totalText)"
        case .downloading:
            return "\(downloadedText) / \(totalText) • \(TeleGrabFormatters.formatSpeed(speedBytesPerSecond))"
        }
    }
}

// MARK: - Native 16-Thread HTTP Range Download Engine (TikiDownload Core)

@MainActor
final class MultiThreadDownloadManager: NSObject, ObservableObject {
    static let maxThreads: Int = 16
    static let multiThreadMinBytes: Int64 = 1_048_576
    static let assemblyBufferBytes: Int = 1_048_576
    private static let maxSegmentRetries: Int = 5

    @Published var activeDownloads: [HTTPActiveDownload] = []
    @Published var isPreparingLink: Bool = false
    @Published var downloadErrorMessage: String?

    var onDownloadCompleted: (() -> Void)?

    private struct ChunkTaskInfo {
        let downloadID: UUID
        let segment: Int
    }

    private struct ChunkRange {
        let start: Int64
        let end: Int64
        var length: Int64 { end - start + 1 }
    }

    private struct SpeedSample {
        let date: Foundation.Date
        let bytes: Int64
    }

    private struct HeadProbeResult {
        let effectiveURL: URL
        let contentLength: Int64
        let acceptsRanges: Bool
        let strongETag: String?
        let contentDisposition: String?
        let mimeType: String?
        let suggestedFilename: String?
    }

    private struct CompletedResponseMetadata: Sendable {
        let statusCode: Int
        let hasHTTPResponse: Bool
        let expectedContentLength: Int64
        let contentRange: String?
        let eTag: String?
        let contentDisposition: String?
        let mimeType: String?
        let suggestedFilename: String?
        let retryAfter: String?
    }

    private lazy var headSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private lazy var downloadSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = Self.maxThreads
        config.waitsForConnectivity = true
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForResource = 60 * 60 * 24
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private var taskInfoByTaskID: [Int: ChunkTaskInfo] = [:]
    private var tasksByTaskID: [Int: URLSessionDownloadTask] = [:]
    private var effectiveURLByID: [UUID: URL] = [:]
    private var hasCustomFileNameByID: [UUID: Bool] = [:]
    private var expectedBytesByID: [UUID: Int64] = [:]
    private var validatorETagByID: [UUID: String] = [:]
    private var segmentCountByID: [UUID: Int] = [:]
    private var segmentRangesByID: [UUID: [Int: ChunkRange]] = [:]
    private var finishedSegmentsByID: [UUID: [Int: URL]] = [:]
    private var completedSegmentBytesByID: [UUID: Int64] = [:]
    private var taskReceivedBytesByID: [UUID: [Int: Int64]] = [:]
    private var speedWindowsByID: [UUID: [SpeedSample]] = [:]
    private var lastProgressPublishUptimeByID: [UUID: TimeInterval] = [:]
    private var concurrencyLimitByID: [UUID: Int] = [:]
    private var segmentRetryCountsByID: [UUID: [Int: Int]] = [:]
    private var retryTasksByID: [UUID: [Int: Task<Void, Never>]] = [:]
    private var assemblingIDs: Set<UUID> = []
    private var fallbackInProgressIDs: Set<UUID> = []
    private var cancelledIDs: Set<UUID> = []
    private var reservedDestinationPaths: Set<String> = []

    var documentsDirectoryURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    var tempRootDirectoryURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("TeleGrabHTTP", isDirectory: true)
    }

    nonisolated private static var incomingStagingDirectoryURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("TeleGrabHTTPIncoming", isDirectory: true)
    }

    override init() {
        super.init()
        let fm = FileManager.default
        try? fm.removeItem(at: tempRootDirectoryURL)
        try? fm.removeItem(at: Self.incomingStagingDirectoryURL)
    }

    func prepareForTermination() {
        for task in tasksByTaskID.values {
            task.cancel()
        }
        for retryMap in retryTasksByID.values {
            for retryTask in retryMap.values {
                retryTask.cancel()
            }
        }
        taskInfoByTaskID.removeAll()
        tasksByTaskID.removeAll()
        retryTasksByID.removeAll()
        let fm = FileManager.default
        try? fm.removeItem(at: tempRootDirectoryURL)
        try? fm.removeItem(at: Self.incomingStagingDirectoryURL)
    }

    private func tempDirectoryURL(for id: UUID) -> URL {
        tempRootDirectoryURL.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func chunkFileURL(for id: UUID, segment: Int) -> URL {
        tempDirectoryURL(for: id).appendingPathComponent("part_\(segment).chunk")
    }

    // MARK: - Public Download API

    func startDownload(from url: URL, customFileName: String) async {
        downloadErrorMessage = nil
        isPreparingLink = true
        defer { isPreparingLink = false }

        let probe: HeadProbeResult
        do {
            probe = try await inspectHeaders(for: url)
        } catch {
            downloadErrorMessage = "Failed to inspect URL: \(error.localizedDescription)"
            return
        }

        let downloadID = UUID()
        let hasCustomName = !TeleGrabFormatters.sanitizeFileName(customFileName).isEmpty
        let finalFileName = resolveTargetFileName(
            customInput: customFileName,
            contentDisposition: probe.contentDisposition,
            suggestedFilename: probe.suggestedFilename,
            mimeType: probe.mimeType,
            sourceURL: probe.effectiveURL,
            fallbackID: downloadID
        )

        let useMultiThread = probe.acceptsRanges && probe.contentLength > Self.multiThreadMinBytes
        let threadCount = useMultiThread ? Self.maxThreads : 1

        let entry = HTTPActiveDownload(
            id: downloadID,
            sourceURL: probe.effectiveURL,
            fileName: finalFileName,
            downloadedBytes: 0,
            totalBytes: max(0, probe.contentLength),
            speedBytesPerSecond: 0,
            phase: .downloading,
            threadCount: threadCount,
            isRanged: useMultiThread
        )

        cancelledIDs.remove(downloadID)
        effectiveURLByID[downloadID] = probe.effectiveURL
        hasCustomFileNameByID[downloadID] = hasCustomName
        if probe.contentLength > 0 {
            expectedBytesByID[downloadID] = probe.contentLength
        }
        if let eTag = probe.strongETag {
            validatorETagByID[downloadID] = eTag
        }

        activeDownloads.insert(entry, at: 0)

        if useMultiThread {
            startRangedDownload(id: downloadID, totalBytes: probe.contentLength, chunkCount: threadCount)
        } else {
            startSingleStreamDownload(id: downloadID)
        }
    }

    func togglePause(id: UUID) {
        guard let index = activeDownloads.firstIndex(where: { $0.id == id }),
              !assemblingIDs.contains(id)
        else {
            return
        }

        if activeDownloads[index].phase == .downloading {
            activeDownloads[index].phase = .paused
            activeDownloads[index].speedBytesPerSecond = 0
            speedWindowsByID[id] = nil

            cancelRetryTasks(for: id)

            let liveTasks = tasksForDownload(id)
            for task in liveTasks where task.state == .running {
                task.suspend()
            }
        } else if activeDownloads[index].phase == .paused {
            activeDownloads[index].phase = .downloading
            speedWindowsByID[id] = nil

            let liveTasks = tasksForDownload(id)
            for task in liveTasks where task.state == .suspended {
                task.resume()
            }

            if activeDownloads[index].isRanged {
                schedulePendingRanges(for: id)
                assembleIfReady(for: id)
            } else if liveTasks.isEmpty {
                startSingleStreamDownload(id: id)
            }
        }
    }

    func cancelDownload(id: UUID) {
        cancelledIDs.insert(id)
        cancelLiveTasks(for: id)
        cancelRetryTasks(for: id)
        activeDownloads.removeAll { $0.id == id }
        if !assemblingIDs.contains(id) {
            cleanupDownloadState(id: id, deleteTempFiles: true)
        } else {
            clearTrackingMaps(for: id)
        }
    }

    // MARK: - HEAD Inspection & Filename Resolution

    private func inspectHeaders(for url: URL) async throws -> HeadProbeResult {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 25

        let (_, response) = try await headSession.data(for: request)
        let effectiveURL = response.url ?? url

        if let http = response as? HTTPURLResponse {
            let status = http.statusCode
            if status == 403 || status == 405 || status == 501 {
                // Presigned or GET-only servers may block HEAD; fall back gracefully to single-stream GET.
                return HeadProbeResult(
                    effectiveURL: effectiveURL,
                    contentLength: -1,
                    acceptsRanges: false,
                    strongETag: nil,
                    contentDisposition: http.value(forHTTPHeaderField: "Content-Disposition"),
                    mimeType: response.mimeType,
                    suggestedFilename: response.suggestedFilename
                )
            }
            guard (200...299).contains(status) else {
                throw NSError(
                    domain: "MultiThreadDownloadManager",
                    code: status,
                    userInfo: [NSLocalizedDescriptionKey: "Server returned HTTP \(status)."]
                )
            }

            let headerLength = http.value(forHTTPHeaderField: "Content-Length")
                .flatMap { Int64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            let contentLength = headerLength ?? response.expectedContentLength
            let acceptsRanges = http.value(forHTTPHeaderField: "Accept-Ranges")?
                .lowercased()
                .contains("bytes") == true
            let rawETag = http.value(forHTTPHeaderField: "ETag")?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let strongETag: String?
            if let rawETag, rawETag.hasPrefix("\""), rawETag.hasSuffix("\""), rawETag.count >= 2 {
                strongETag = rawETag
            } else {
                strongETag = nil
            }

            return HeadProbeResult(
                effectiveURL: effectiveURL,
                contentLength: contentLength,
                acceptsRanges: acceptsRanges,
                strongETag: strongETag,
                contentDisposition: http.value(forHTTPHeaderField: "Content-Disposition"),
                mimeType: response.mimeType,
                suggestedFilename: response.suggestedFilename
            )
        }

        return HeadProbeResult(
            effectiveURL: effectiveURL,
            contentLength: response.expectedContentLength,
            acceptsRanges: false,
            strongETag: nil,
            contentDisposition: nil,
            mimeType: response.mimeType,
            suggestedFilename: response.suggestedFilename
        )
    }

    private func extractDispositionFileName(from contentDisposition: String?) -> String? {
        guard let disposition = contentDisposition, !disposition.isEmpty else { return nil }

        if let range = disposition.range(
            of: #"filename\*\s*=\s*UTF-8''([^;]+)"#,
            options: [.regularExpression, .caseInsensitive]
        ) {
            let value = String(disposition[range]).replacingOccurrences(
                of: #"^filename\*\s*=\s*UTF-8''"#,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
            let decoded = (value.removingPercentEncoding ?? value)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            if !decoded.isEmpty { return decoded }
        }

        if let range = disposition.range(
            of: #"filename\s*=\s*"?([^;"]+)"#,
            options: [.regularExpression, .caseInsensitive]
        ) {
            let value = String(disposition[range]).replacingOccurrences(
                of: #"^filename\s*=\s*"?"#,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
            let cleaned = value.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            if !cleaned.isEmpty { return cleaned }
        }

        return nil
    }

    private func inferredFileExtension(for mimeType: String?) -> String? {
        guard let rawMime = mimeType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !rawMime.isEmpty
        else {
            return nil
        }
        let baseMime = rawMime.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? rawMime
        switch baseMime {
        case "application/octet-stream", "binary/octet-stream", "text/html", "application/xhtml+xml":
            return nil
        default:
            return TeleGrabFormatters.fileExtension(forMimeType: baseMime)
        }
    }

    private func resolveTargetFileName(
        customInput: String,
        contentDisposition: String?,
        suggestedFilename: String?,
        mimeType: String?,
        sourceURL: URL,
        fallbackID: UUID
    ) -> String {
        var detectedName = extractDispositionFileName(from: contentDisposition)
        if detectedName == nil,
           let suggested = suggestedFilename?.trimmingCharacters(in: .whitespacesAndNewlines),
           !suggested.isEmpty,
           suggested.lowercased() != "unknown" {
            detectedName = suggested
        }
        if detectedName == nil {
            let rawLast = sourceURL.lastPathComponent
            let decodedLast = rawLast.removingPercentEncoding ?? rawLast
            if !decodedLast.isEmpty && decodedLast != "/" {
                detectedName = decodedLast
            }
        }

        let sanitizedOriginal = TeleGrabFormatters.sanitizeFileName(detectedName ?? "")
        let originalExt = (sanitizedOriginal as NSString).pathExtension
        let inferredExt = !originalExt.isEmpty
            ? originalExt
            : (inferredFileExtension(for: mimeType) ?? "")

        let sanitizedCustom = TeleGrabFormatters.sanitizeFileName(customInput)
        if !sanitizedCustom.isEmpty {
            let customExt = (sanitizedCustom as NSString).pathExtension
            if customExt.isEmpty && !inferredExt.isEmpty {
                return "\(sanitizedCustom).\(inferredExt)"
            }
            return sanitizedCustom
        }

        if !sanitizedOriginal.isEmpty {
            if originalExt.isEmpty && !inferredExt.isEmpty {
                return "\(sanitizedOriginal).\(inferredExt)"
            }
            return sanitizedOriginal
        }

        let fallbackBase = "download_\(fallbackID.uuidString.prefix(6))"
        return inferredExt.isEmpty ? fallbackBase : "\(fallbackBase).\(inferredExt)"
    }

    // MARK: - Range Partitioning & Scheduling

    private func startRangedDownload(id: UUID, totalBytes: Int64, chunkCount: Int) {
        let dir = tempDirectoryURL(for: id)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            failDownload(id: id, message: "Could not create temp chunk directory: \(error.localizedDescription)")
            return
        }

        let chunkSize = totalBytes / Int64(chunkCount)
        var ranges: [Int: ChunkRange] = [:]
        for segment in 0..<chunkCount {
            let start = Int64(segment) * chunkSize
            let end = (segment == chunkCount - 1) ? (totalBytes - 1) : (start + chunkSize - 1)
            ranges[segment] = ChunkRange(start: start, end: end)
        }

        segmentCountByID[id] = chunkCount
        segmentRangesByID[id] = ranges
        finishedSegmentsByID[id] = [:]
        completedSegmentBytesByID[id] = 0
        taskReceivedBytesByID[id] = [:]
        concurrencyLimitByID[id] = chunkCount
        segmentRetryCountsByID[id] = [:]
        speedWindowsByID[id] = []

        schedulePendingRanges(for: id)
    }

    private func schedulePendingRanges(for id: UUID) {
        guard !cancelledIDs.contains(id),
              !assemblingIDs.contains(id),
              !fallbackInProgressIDs.contains(id),
              let item = activeDownloads.first(where: { $0.id == id }),
              item.phase == .downloading,
              let ranges = segmentRangesByID[id],
              let url = effectiveURLByID[id]
        else {
            return
        }

        let activeSegments = Set(
            taskInfoByTaskID.values
                .filter { $0.downloadID == id }
                .map(\.segment)
        )
        let pendingRetrySegments = Set(retryTasksByID[id]?.keys.map { $0 } ?? [])
        let limit = concurrencyLimitByID[id] ?? ranges.count
        var availableSlots = max(0, limit - activeSegments.count)

        for segment in ranges.keys.sorted() where availableSlots > 0 {
            guard !activeSegments.contains(segment),
                  !pendingRetrySegments.contains(segment),
                  finishedSegmentsByID[id]?[segment] == nil,
                  let range = ranges[segment]
            else {
                continue
            }

            var request = URLRequest(url: url)
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue("bytes=\(range.start)-\(range.end)", forHTTPHeaderField: "Range")
            if let eTag = validatorETagByID[id] {
                request.setValue(eTag, forHTTPHeaderField: "If-Range")
            }
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 60 * 60

            let task = downloadSession.downloadTask(with: request)
            task.taskDescription = "\(id.uuidString):\(segment):\(ranges.count)"
            taskInfoByTaskID[task.taskIdentifier] = ChunkTaskInfo(downloadID: id, segment: segment)
            tasksByTaskID[task.taskIdentifier] = task
            availableSlots -= 1
            task.resume()
        }
    }

    private func startSingleStreamDownload(id: UUID) {
        guard !cancelledIDs.contains(id),
              let url = effectiveURLByID[id]
        else {
            return
        }

        var request = URLRequest(url: url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 60 * 60

        segmentCountByID[id] = 1
        completedSegmentBytesByID[id] = 0
        taskReceivedBytesByID[id] = [:]
        speedWindowsByID[id] = []

        let task = downloadSession.downloadTask(with: request)
        task.taskDescription = "\(id.uuidString):0:1"
        taskInfoByTaskID[task.taskIdentifier] = ChunkTaskInfo(downloadID: id, segment: 0)
        tasksByTaskID[task.taskIdentifier] = task
        task.resume()
    }

    private func fallbackToSingleStream(id: UUID) {
        guard !fallbackInProgressIDs.contains(id),
              !cancelledIDs.contains(id),
              let index = activeDownloads.firstIndex(where: { $0.id == id })
        else {
            return
        }

        fallbackInProgressIDs.insert(id)
        cancelLiveTasks(for: id)
        cancelRetryTasks(for: id)
        try? FileManager.default.removeItem(at: tempDirectoryURL(for: id))

        segmentRangesByID.removeValue(forKey: id)
        finishedSegmentsByID.removeValue(forKey: id)
        completedSegmentBytesByID.removeValue(forKey: id)
        taskReceivedBytesByID.removeValue(forKey: id)
        speedWindowsByID.removeValue(forKey: id)
        segmentRetryCountsByID.removeValue(forKey: id)
        validatorETagByID.removeValue(forKey: id)
        concurrencyLimitByID.removeValue(forKey: id)

        activeDownloads[index].isRanged = false
        activeDownloads[index].threadCount = 1
        activeDownloads[index].downloadedBytes = 0
        activeDownloads[index].speedBytesPerSecond = 0
        activeDownloads[index].phase = .downloading

        fallbackInProgressIDs.remove(id)
        startSingleStreamDownload(id: id)
    }

    // MARK: - Progress, Completion & Retries

    private func updateAggregateProgress(
        for id: UUID,
        taskID: Int? = nil,
        taskBytes: Int64? = nil,
        taskExpected: Int64? = nil,
        force: Bool = false
    ) {
        guard !cancelledIDs.contains(id),
              let index = activeDownloads.firstIndex(where: { $0.id == id })
        else {
            return
        }

        if let taskID, let taskBytes {
            taskReceivedBytesByID[id, default: [:]][taskID] = max(0, taskBytes)
        }
        if let taskExpected, taskExpected > 0, (expectedBytesByID[id] ?? 0) <= 0 {
            expectedBytesByID[id] = taskExpected
        }

        if !force {
            let nowUptime = ProcessInfo.processInfo.systemUptime
            if let last = lastProgressPublishUptimeByID[id], nowUptime - last < 0.25 {
                return
            }
            lastProgressPublishUptimeByID[id] = nowUptime
        }

        let completedBytes = completedSegmentBytesByID[id] ?? 0
        let activeBytes = taskReceivedBytesByID[id]?.values.reduce(Int64(0), +) ?? 0
        let aggregate = max(0, completedBytes + activeBytes)

        var entry = activeDownloads[index]
        if let expected = expectedBytesByID[id], expected > 0 {
            entry.totalBytes = expected
            entry.downloadedBytes = min(expected, aggregate)
        } else {
            entry.downloadedBytes = aggregate
        }

        if entry.phase == .downloading {
            let now = Foundation.Date()
            var window = speedWindowsByID[id] ?? []
            if let last = window.last, aggregate < last.bytes || now.timeIntervalSince(last.date) > 5.0 {
                window = []
            }
            window.append(SpeedSample(date: now, bytes: aggregate))
            window = window.filter { now.timeIntervalSince($0.date) <= 3.0 }
            speedWindowsByID[id] = window

            if let first = window.first {
                let elapsed = now.timeIntervalSince(first.date)
                if elapsed >= 0.3 {
                    let delta = max(0, aggregate - first.bytes)
                    entry.speedBytesPerSecond = Double(delta) / elapsed
                }
            }
        } else {
            entry.speedBytesPerSecond = 0
        }

        activeDownloads[index] = entry
    }

    private func handleCompletedDownloadTask(
        taskIdentifier: Int,
        metadata: CompletedResponseMetadata,
        stagingURL: URL
    ) {
        let fm = FileManager.default
        guard let info = taskInfoByTaskID.removeValue(forKey: taskIdentifier) else {
            tasksByTaskID.removeValue(forKey: taskIdentifier)
            try? fm.removeItem(at: stagingURL)
            return
        }
        tasksByTaskID.removeValue(forKey: taskIdentifier)

        let id = info.downloadID
        guard !cancelledIDs.contains(id),
              !fallbackInProgressIDs.contains(id),
              let index = activeDownloads.firstIndex(where: { $0.id == id })
        else {
            try? fm.removeItem(at: stagingURL)
            return
        }

        let isRanged = activeDownloads[index].isRanged
        let status = metadata.statusCode

        if metadata.hasHTTPResponse && (status == 429 || status == 503) {
            try? fm.removeItem(at: stagingURL)
            taskReceivedBytesByID[id]?[taskIdentifier] = nil
            if isRanged {
                retrySegment(
                    downloadID: id,
                    segment: info.segment,
                    statusCode: status,
                    retryAfterHeader: metadata.retryAfter,
                    reason: "Server returned HTTP \(status)"
                )
            } else {
                failDownload(id: id, message: "Server returned HTTP \(status). Please try again later.")
            }
            return
        }

        // Refine auto-detected filename from Content-Disposition if the user did not supply a custom name.
        if hasCustomFileNameByID[id] != true,
           (status == 200 || status == 206),
           extractDispositionFileName(from: metadata.contentDisposition) != nil,
           let url = effectiveURLByID[id] {
            activeDownloads[index].fileName = resolveTargetFileName(
                customInput: "",
                contentDisposition: metadata.contentDisposition,
                suggestedFilename: metadata.suggestedFilename,
                mimeType: metadata.mimeType,
                sourceURL: url,
                fallbackID: id
            )
        }

        if isRanged {
            guard metadata.hasHTTPResponse else {
                try? fm.removeItem(at: stagingURL)
                fallbackToSingleStream(id: id)
                return
            }
            if status == 200 {
                // Server ignored Range header and sent the whole body; switch safely to single-stream.
                try? fm.removeItem(at: stagingURL)
                fallbackToSingleStream(id: id)
                return
            }
            guard status == 206 else {
                try? fm.removeItem(at: stagingURL)
                taskReceivedBytesByID[id]?[taskIdentifier] = nil
                if (500...599).contains(status) {
                    retrySegment(
                        downloadID: id,
                        segment: info.segment,
                        statusCode: status,
                        retryAfterHeader: metadata.retryAfter,
                        reason: "Server returned HTTP \(status)"
                    )
                } else {
                    failDownload(id: id, message: "Server returned HTTP \(status) for partial download.")
                }
                return
            }

            guard let range = segmentRangesByID[id]?[info.segment],
                  let totalBytes = expectedBytesByID[id],
                  contentRangeMatches(metadata.contentRange, start: range.start, end: range.end, total: totalBytes)
            else {
                try? fm.removeItem(at: stagingURL)
                fallbackToSingleStream(id: id)
                return
            }

            if let expectedETag = validatorETagByID[id],
               let responseETag = metadata.eTag?.trimmingCharacters(in: .whitespacesAndNewlines),
               !responseETag.isEmpty,
               responseETag != expectedETag {
                try? fm.removeItem(at: stagingURL)
                failDownload(id: id, message: "Remote file changed during download (ETag mismatch).")
                return
            }

            let actualSize = ((try? fm.attributesOfItem(atPath: stagingURL.path)[.size]) as? NSNumber)?.int64Value ?? -1
            let expectedRespLen = metadata.expectedContentLength
            guard actualSize == range.length && (expectedRespLen <= 0 || expectedRespLen == range.length) else {
                try? fm.removeItem(at: stagingURL)
                taskReceivedBytesByID[id]?[taskIdentifier] = nil
                retrySegment(
                    downloadID: id,
                    segment: info.segment,
                    statusCode: status,
                    retryAfterHeader: nil,
                    reason: "Incomplete chunk received (\(actualSize)/\(range.length) bytes)"
                )
                return
            }

            let partURL = chunkFileURL(for: id, segment: info.segment)
            do {
                try fm.createDirectory(at: tempDirectoryURL(for: id), withIntermediateDirectories: true)
                try? fm.removeItem(at: partURL)
                try fm.moveItem(at: stagingURL, to: partURL)

                finishedSegmentsByID[id, default: [:]][info.segment] = partURL
                completedSegmentBytesByID[id, default: 0] += actualSize
                taskReceivedBytesByID[id]?[taskIdentifier] = nil
                segmentRetryCountsByID[id]?[info.segment] = nil

                schedulePendingRanges(for: id)
                updateAggregateProgress(for: id, force: true)
                assembleIfReady(for: id)
            } catch {
                try? fm.removeItem(at: stagingURL)
                failDownload(id: id, message: "Failed to save temporary chunk: \(error.localizedDescription)")
            }
        } else {
            if metadata.hasHTTPResponse && !(200...299).contains(status) {
                try? fm.removeItem(at: stagingURL)
                failDownload(id: id, message: "Server returned HTTP \(status).")
                return
            }

            let destinationURL = uniqueDestinationURL(for: activeDownloads[index].fileName)
            reservedDestinationPaths.insert(destinationURL.path)
            defer { reservedDestinationPaths.remove(destinationURL.path) }

            do {
                try fm.moveItem(at: stagingURL, to: destinationURL)
                try? fm.setAttributes(
                    [.modificationDate: Foundation.Date()],
                    ofItemAtPath: destinationURL.path
                )
                activeDownloads.removeAll { $0.id == id }
                cleanupDownloadState(id: id, deleteTempFiles: true)
                onDownloadCompleted?()
            } catch {
                try? fm.removeItem(at: stagingURL)
                failDownload(id: id, message: "Downloaded file could not be saved to Documents: \(error.localizedDescription)")
            }
        }
    }

    private func handleTaskError(
        taskIdentifier: Int,
        domain: String,
        code: Int,
        localizedDescription: String
    ) {
        guard let info = taskInfoByTaskID.removeValue(forKey: taskIdentifier) else {
            tasksByTaskID.removeValue(forKey: taskIdentifier)
            return
        }
        tasksByTaskID.removeValue(forKey: taskIdentifier)

        let id = info.downloadID
        guard !cancelledIDs.contains(id),
              !fallbackInProgressIDs.contains(id),
              let item = activeDownloads.first(where: { $0.id == id }),
              item.phase != .paused
        else {
            return
        }

        taskReceivedBytesByID[id]?[taskIdentifier] = nil

        let transientCodes: Set<Int> = [
            NSURLErrorTimedOut,
            NSURLErrorNetworkConnectionLost,
            NSURLErrorNotConnectedToInternet,
            NSURLErrorCannotConnectToHost,
            NSURLErrorCannotFindHost,
            NSURLErrorDNSLookupFailed
        ]

        if item.isRanged && domain == NSURLErrorDomain && transientCodes.contains(code) {
            retrySegment(
                downloadID: id,
                segment: info.segment,
                statusCode: 0,
                retryAfterHeader: nil,
                reason: localizedDescription
            )
        } else {
            failDownload(id: id, message: localizedDescription)
        }
    }

    private func retrySegment(
        downloadID id: UUID,
        segment: Int,
        statusCode: Int,
        retryAfterHeader: String?,
        reason: String
    ) {
        guard !cancelledIDs.contains(id),
              let index = activeDownloads.firstIndex(where: { $0.id == id })
        else {
            return
        }

        let attempt = (segmentRetryCountsByID[id]?[segment] ?? 0) + 1
        segmentRetryCountsByID[id, default: [:]][segment] = attempt

        if statusCode == 429 {
            let currentLimit = concurrencyLimitByID[id] ?? Self.maxThreads
            concurrencyLimitByID[id] = max(1, currentLimit / 2)
        }

        if attempt > Self.maxSegmentRetries {
            // Preserve completed chunks in tmp/ and pause so the user can resume later.
            activeDownloads[index].phase = .paused
            activeDownloads[index].speedBytesPerSecond = 0
            speedWindowsByID[id] = nil
            cancelRetryTasks(for: id)
            for task in tasksForDownload(id) where task.state == .running {
                task.suspend()
            }
            downloadErrorMessage = "Chunk \(segment + 1) paused after \(Self.maxSegmentRetries) retries (\(reason)). Tap resume to continue."
            return
        }

        let backoffDelay: TimeInterval
        if let retryAfterHeader,
           let parsedSeconds = Double(retryAfterHeader.trimmingCharacters(in: .whitespacesAndNewlines)),
           parsedSeconds.isFinite {
            backoffDelay = min(30, max(1, parsedSeconds))
        } else {
            backoffDelay = min(30, pow(2.0, Double(min(5, max(0, attempt - 1)))))
        }

        retryTasksByID[id]?[segment]?.cancel()
        let retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(backoffDelay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            if var map = self.retryTasksByID[id] {
                map.removeValue(forKey: segment)
                self.retryTasksByID[id] = map.isEmpty ? nil : map
            }
            guard !self.cancelledIDs.contains(id),
                  self.activeDownloads.contains(where: { $0.id == id && $0.phase == .downloading })
            else {
                return
            }
            self.schedulePendingRanges(for: id)
        }
        retryTasksByID[id, default: [:]][segment] = retryTask
    }

    private func contentRangeMatches(_ headerValue: String?, start: Int64, end: Int64, total: Int64) -> Bool {
        guard let raw = headerValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return false
        }
        let exact = "bytes \(start)-\(end)/\(total)"
        let wildcard = "bytes \(start)-\(end)/*"
        return raw == exact || raw == wildcard
    }

    // MARK: - Sequential File Assembly into Root Documents/

    private func assembleIfReady(for id: UUID) {
        guard !cancelledIDs.contains(id),
              let segmentCount = segmentCountByID[id],
              let finished = finishedSegmentsByID[id],
              finished.count == segmentCount,
              let ranges = segmentRangesByID[id],
              let totalBytes = expectedBytesByID[id],
              let index = activeDownloads.firstIndex(where: { $0.id == id }),
              assemblingIDs.insert(id).inserted
        else {
            return
        }

        activeDownloads[index].phase = .assembling
        activeDownloads[index].speedBytesPerSecond = 0

        let tempDir = tempDirectoryURL(for: id)
        let assemblyURL = tempDir.appendingPathComponent("assembling.tmp")
        let destinationURL = uniqueDestinationURL(for: activeDownloads[index].fileName)
        reservedDestinationPaths.insert(destinationURL.path)

        var bgTaskID: UIBackgroundTaskIdentifier = .invalid
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "TeleGrabAssemble") {
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
                bgTaskID = .invalid
            }
        }

        let orderedSegments: [(URL, Int64)] = (0..<segmentCount).compactMap { segment in
            guard let partURL = finished[segment], let range = ranges[segment] else { return nil }
            return (partURL, range.length)
        }
        guard orderedSegments.count == segmentCount else {
            reservedDestinationPaths.remove(destinationURL.path)
            assemblingIDs.remove(id)
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
                bgTaskID = .invalid
            }
            failDownload(id: id, message: "Missing downloaded chunks required for assembly.")
            return
        }

        let bufferSize = Self.assemblyBufferBytes

        Task { @MainActor [weak self] in
            defer {
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                    bgTaskID = .invalid
                }
            }

            do {
                try await Task.detached(priority: .utility) {
                    let fm = FileManager.default
                    try? fm.removeItem(at: assemblyURL)
                    guard fm.createFile(atPath: assemblyURL.path, contents: nil) else {
                        throw CocoaError(.fileWriteUnknown)
                    }

                    let outputHandle = try FileHandle(forWritingTo: assemblyURL)
                    var outputClosed = false
                    defer {
                        if !outputClosed {
                            try? outputHandle.close()
                        }
                    }

                    for (partURL, expectedLength) in orderedSegments {
                        guard fm.fileExists(atPath: partURL.path) else {
                            throw CocoaError(.fileReadNoSuchFile)
                        }
                        let partSize = ((try fm.attributesOfItem(atPath: partURL.path)[.size]) as? NSNumber)?.int64Value ?? -1
                        guard partSize == expectedLength else {
                            throw CocoaError(.fileReadCorruptFile)
                        }

                        let inputHandle = try FileHandle(forReadingFrom: partURL)
                        defer { try? inputHandle.close() }

                        var copied: Int64 = 0
                        while true {
                            let shouldBreak: Bool = try autoreleasepool {
                                let data = try inputHandle.read(upToCount: bufferSize) ?? Data()
                                if data.isEmpty {
                                    return true
                                }
                                try outputHandle.write(contentsOf: data)
                                copied += Int64(data.count)
                                return false
                            }
                            if shouldBreak { break }
                        }

                        guard copied == expectedLength else {
                            throw CocoaError(.fileReadCorruptFile)
                        }

                        try outputHandle.synchronize()
                        try? fm.removeItem(at: partURL)
                    }

                    try outputHandle.synchronize()
                    try outputHandle.close()
                    outputClosed = true

                    let finalSize = ((try fm.attributesOfItem(atPath: assemblyURL.path)[.size]) as? NSNumber)?.int64Value ?? -1
                    guard finalSize == totalBytes else {
                        throw CocoaError(.fileReadCorruptFile)
                    }

                    try fm.moveItem(at: assemblyURL, to: destinationURL)
                    try? fm.setAttributes(
                        [.modificationDate: Foundation.Date()],
                        ofItemAtPath: destinationURL.path
                    )
                    try? fm.removeItem(at: tempDir)
                }.value

                guard let self else { return }
                self.reservedDestinationPaths.remove(destinationURL.path)
                self.assemblingIDs.remove(id)

                if self.cancelledIDs.contains(id) {
                    try? FileManager.default.removeItem(at: destinationURL)
                    self.cleanupDownloadState(id: id, deleteTempFiles: true)
                    return
                }

                self.activeDownloads.removeAll { $0.id == id }
                self.cleanupDownloadState(id: id, deleteTempFiles: true)
                self.onDownloadCompleted?()
            } catch {
                guard let self else { return }
                try? FileManager.default.removeItem(at: assemblyURL)
                try? FileManager.default.removeItem(at: tempDir)
                self.reservedDestinationPaths.remove(destinationURL.path)
                self.assemblingIDs.remove(id)
                let wasCancelled = self.cancelledIDs.contains(id)
                self.activeDownloads.removeAll { $0.id == id }
                self.cleanupDownloadState(id: id, deleteTempFiles: true)
                if !wasCancelled {
                    self.downloadErrorMessage = "Failed to assemble downloaded file: \(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: - Helpers & Cleanup

    private func tasksForDownload(_ id: UUID) -> [URLSessionDownloadTask] {
        let taskIDs = taskInfoByTaskID.filter { $0.value.downloadID == id }.map(\.key)
        return taskIDs.compactMap { tasksByTaskID[$0] }
    }

    private func cancelLiveTasks(for id: UUID) {
        let taskIDs = taskInfoByTaskID.filter { $0.value.downloadID == id }.map(\.key)
        for taskID in taskIDs {
            tasksByTaskID.removeValue(forKey: taskID)?.cancel()
            taskInfoByTaskID.removeValue(forKey: taskID)
        }
    }

    private func cancelRetryTasks(for id: UUID) {
        if let retries = retryTasksByID.removeValue(forKey: id) {
            for retryTask in retries.values {
                retryTask.cancel()
            }
        }
    }

    private func failDownload(id: UUID, message: String) {
        cancelLiveTasks(for: id)
        cancelRetryTasks(for: id)
        activeDownloads.removeAll { $0.id == id }
        cleanupDownloadState(id: id, deleteTempFiles: true)
        downloadErrorMessage = message
    }

    private func clearTrackingMaps(for id: UUID) {
        effectiveURLByID.removeValue(forKey: id)
        hasCustomFileNameByID.removeValue(forKey: id)
        expectedBytesByID.removeValue(forKey: id)
        validatorETagByID.removeValue(forKey: id)
        segmentCountByID.removeValue(forKey: id)
        segmentRangesByID.removeValue(forKey: id)
        finishedSegmentsByID.removeValue(forKey: id)
        completedSegmentBytesByID.removeValue(forKey: id)
        taskReceivedBytesByID.removeValue(forKey: id)
        speedWindowsByID.removeValue(forKey: id)
        lastProgressPublishUptimeByID.removeValue(forKey: id)
        concurrencyLimitByID.removeValue(forKey: id)
        segmentRetryCountsByID.removeValue(forKey: id)
        fallbackInProgressIDs.remove(id)
    }

    private func cleanupDownloadState(id: UUID, deleteTempFiles: Bool) {
        clearTrackingMaps(for: id)
        cancelledIDs.remove(id)
        if deleteTempFiles {
            try? FileManager.default.removeItem(at: tempDirectoryURL(for: id))
        }
    }

    private func uniqueDestinationURL(for fileName: String) -> URL {
        let nsName = fileName as NSString
        let baseName = nsName.deletingPathExtension
        let ext = nsName.pathExtension

        var candidate = documentsDirectoryURL.appendingPathComponent(fileName)
        var counter = 1

        while FileManager.default.fileExists(atPath: candidate.path)
                || reservedDestinationPaths.contains(candidate.path) {
            let nextName = ext.isEmpty ? "\(baseName) (\(counter))" : "\(baseName) (\(counter)).\(ext)"
            candidate = documentsDirectoryURL.appendingPathComponent(nextName)
            counter += 1
        }
        return candidate
    }
}

extension MultiThreadDownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let taskID = downloadTask.taskIdentifier
        Task { @MainActor [weak self] in
            guard let self, let info = self.taskInfoByTaskID[taskID] else { return }
            let isSingle = (self.segmentCountByID[info.downloadID] ?? 1) == 1
            self.updateAggregateProgress(
                for: info.downloadID,
                taskID: taskID,
                taskBytes: totalBytesWritten,
                taskExpected: isSingle ? totalBytesExpectedToWrite : nil,
                force: false
            )
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // Move URLSession's ephemeral file synchronously before returning from this delegate callback.
        let fm = FileManager.default
        let stagingDir = Self.incomingStagingDirectoryURL
        let stagingURL = stagingDir.appendingPathComponent("\(UUID().uuidString).download")
        let taskID = downloadTask.taskIdentifier

        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            do {
                try fm.moveItem(at: location, to: stagingURL)
            } catch {
                guard fm.fileExists(atPath: location.path) else { throw error }
                try fm.copyItem(at: location, to: stagingURL)
            }
        } catch {
            try? fm.removeItem(at: stagingURL)
            let reason = error.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, let info = self.taskInfoByTaskID.removeValue(forKey: taskID) else { return }
                self.tasksByTaskID.removeValue(forKey: taskID)
                self.failDownload(id: info.downloadID, message: "Could not stage downloaded data: \(reason)")
            }
            return
        }

        let response = downloadTask.response
        let http = response as? HTTPURLResponse
        let metadata = CompletedResponseMetadata(
            statusCode: http?.statusCode ?? 0,
            hasHTTPResponse: http != nil,
            expectedContentLength: response?.expectedContentLength ?? -1,
            contentRange: http?.value(forHTTPHeaderField: "Content-Range"),
            eTag: http?.value(forHTTPHeaderField: "ETag"),
            contentDisposition: http?.value(forHTTPHeaderField: "Content-Disposition"),
            mimeType: response?.mimeType,
            suggestedFilename: response?.suggestedFilename,
            retryAfter: http?.value(forHTTPHeaderField: "Retry-After")
        )

        Task { @MainActor [weak self] in
            self?.handleCompletedDownloadTask(
                taskIdentifier: taskID,
                metadata: metadata,
                stagingURL: stagingURL
            )
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Swift.Error?
    ) {
        guard let error else { return }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        let taskID = task.taskIdentifier
        let domain = nsError.domain
        let code = nsError.code
        let message = error.localizedDescription
        Task { @MainActor [weak self] in
            self?.handleTaskError(
                taskIdentifier: taskID,
                domain: domain,
                code: code,
                localizedDescription: message
            )
        }
    }
}

// MARK: - Design System Tokens

enum TeleGrabTheme {
    // Surfaces & Borders
    static let background = Color(hex: 0x000000)
    static let surfaceCard = Color(hex: 0x1C1C1E)
    static let surfaceInput = Color(hex: 0x141416)
    static let surfaceElevated = Color(hex: 0x2C2C2E)
    static let borderSubtle = Color(hex: 0x2C2C2E)
    static let tabBar = Color(hex: 0x0D0D0F)

    // Typography
    static let textPrimary = Color(hex: 0xFFFFFF)
    static let textSecondary = Color(hex: 0x98989F)
    static let textTertiary = Color(hex: 0x636366)

    // Accents & Status
    static let primaryBlue = Color(hex: 0x0066CC)
    static let iosAccentBlue = Color(hex: 0x0A84FF)
    static let accentBlue = Color(hex: 0x4DA3FF)
    static let accentBlueTint = Color(hex: 0x0A2540)
    static let statusGreen = Color(hex: 0x30D158)
    static let statusGreenBg = Color(hex: 0x0B2914)
    static let statusAmber = Color(hex: 0xFF9F0A)
    static let statusAmberBg = Color(hex: 0x2B2108)
    static let destructive = Color(hex: 0xFF453A)
    static let destructiveBg = Color(hex: 0x2B1110)

    // Corner Radii
    static let radiusXS: CGFloat = 8
    static let radiusSM: CGFloat = 10
    static let radiusMD: CGFloat = 12
    static let radiusLG: CGFloat = 16

    // Spacing
    static let spaceXS: CGFloat = 4
    static let spaceSM: CGFloat = 8
    static let spaceMD: CGFloat = 12
    static let spaceLG: CGFloat = 16
    static let spaceXL: CGFloat = 20
    static let spaceSection: CGFloat = 24
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let red = Double((hex >> 16) & 0xFF) / 255.0
        let green = Double((hex >> 8) & 0xFF) / 255.0
        let blue = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }
}

// MARK: - Root Container & Custom 2-Tab Navigation

enum TeleGrabTab: Hashable {
    case downloader
    case settings
}

struct ContentView: View {
    @EnvironmentObject private var manager: TeleGrabManager
    @EnvironmentObject private var httpManager: MultiThreadDownloadManager

    @State private var selectedTab: TeleGrabTab = .downloader
    @State private var playingItem: CompletedDownload?
    @State private var sharingItem: CompletedDownload?

    var body: some View {
        ZStack {
            TeleGrabTheme.background
                .ignoresSafeArea()

            Group {
                switch selectedTab {
                case .downloader:
                    DownloaderTabView(
                        selectedTab: $selectedTab,
                        playingItem: $playingItem,
                        sharingItem: $sharingItem
                    )
                case .settings:
                    SettingsTabView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            httpManager.onDownloadCompleted = {
                manager.refreshCompletedFiles()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            TeleGrabTabBar(selectedTab: $selectedTab)
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .fullScreenCover(item: $playingItem) { item in
            VideoPlayerSheet(item: item) {
                playingItem = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    sharingItem = item
                }
            }
        }
        .sheet(item: $sharingItem) { item in
            ShareSheet(items: [item.url])
        }
    }
}

private struct TeleGrabTabBar: View {
    @Binding var selectedTab: TeleGrabTab

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(TeleGrabTheme.borderSubtle)
                .frame(height: 1)

            HStack(spacing: 0) {
                tabButton(
                    tab: .downloader,
                    title: "Downloader",
                    activeSymbol: "arrow.down.circle.fill",
                    inactiveSymbol: "arrow.down.circle"
                )
                tabButton(
                    tab: .settings,
                    title: "Settings",
                    activeSymbol: "gearshape.fill",
                    inactiveSymbol: "gearshape"
                )
            }
            .padding(.horizontal, TeleGrabTheme.spaceXL)
            .padding(.top, TeleGrabTheme.spaceSM)
            .padding(.bottom, TeleGrabTheme.spaceSM)
            .background(TeleGrabTheme.tabBar.ignoresSafeArea(edges: .bottom))
        }
    }

    private func tabButton(
        tab: TeleGrabTab,
        title: String,
        activeSymbol: String,
        inactiveSymbol: String
    ) -> some View {
        let isSelected = selectedTab == tab
        return Button {
            selectedTab = tab
        } label: {
            VStack(spacing: TeleGrabTheme.spaceXS) {
                Image(systemName: isSelected ? activeSymbol : inactiveSymbol)
                    .font(.system(size: 22, weight: .medium))
                    .frame(height: 24)
                SwiftUI.Text(title)
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundColor(isSelected ? TeleGrabTheme.accentBlue : TeleGrabTheme.textSecondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, TeleGrabTheme.spaceXS)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Downloader Tab

private struct DownloaderTabView: View {
    @EnvironmentObject private var manager: TeleGrabManager
    @EnvironmentObject private var httpManager: MultiThreadDownloadManager

    @Binding var selectedTab: TeleGrabTab
    @Binding var playingItem: CompletedDownload?
    @Binding var sharingItem: CompletedDownload?

    @State private var urlText: String = ""
    @State private var customFilename: String = ""
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case url
        case customFilename
    }

    private var isSubmitting: Bool {
        manager.isResolvingLink || httpManager.isPreparingLink
    }

    private var ctaButtonTitle: String {
        if manager.isResolvingLink {
            return "Fetching from Telegram..."
        }
        if httpManager.isPreparingLink {
            return "Inspecting URL..."
        }
        switch DownloadURLRouter.classify(urlText) {
        case .telegram:
            return "Download from Telegram"
        case .http:
            return "Download File"
        case .invalid:
            return "Download"
        }
    }

    private var activeDownloadCount: Int {
        manager.activeDownloads.count + httpManager.activeDownloads.count
    }

    private var activeErrorMessage: String? {
        manager.downloadErrorMessage ?? httpManager.downloadErrorMessage
    }

    var body: some View {
        VStack(spacing: 0) {
            topHeader

            ScrollView {
                VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSection) {
                    inputCard
                    activeSection
                    completedSection
                }
                .padding(.horizontal, TeleGrabTheme.spaceLG)
                .padding(.top, TeleGrabTheme.spaceSM)
                .padding(.bottom, TeleGrabTheme.spaceXL)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(TeleGrabTheme.background)
        .onAppear {
            manager.refreshCompletedFiles()
        }
    }

    private var topHeader: some View {
        HStack(alignment: .center, spacing: TeleGrabTheme.spaceSM) {
            SwiftUI.Text("TeleGrab")
                .font(.system(size: 30, weight: .bold))
                .tracking(-0.4)
                .foregroundColor(TeleGrabTheme.textPrimary)

            Spacer(minLength: TeleGrabTheme.spaceSM)

            connectionStatusBadge
        }
        .padding(.horizontal, TeleGrabTheme.spaceLG)
        .padding(.top, TeleGrabTheme.spaceXL)
        .padding(.bottom, TeleGrabTheme.spaceMD)
        .background(TeleGrabTheme.background)
    }

    @ViewBuilder
    private var connectionStatusBadge: some View {
        if manager.authPhase.isAuthorized {
            let label = manager.connectedPhoneNumber.isEmpty
                ? "Connected"
                : "Connected · \(manager.connectedPhoneNumber)"
            HStack(spacing: TeleGrabTheme.spaceXS + 2) {
                Circle()
                    .fill(TeleGrabTheme.statusGreen)
                    .frame(width: 8, height: 8)
                SwiftUI.Text(label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(TeleGrabTheme.statusGreen)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .padding(.horizontal, TeleGrabTheme.spaceMD)
            .padding(.vertical, TeleGrabTheme.spaceXS + 1)
            .background(
                Capsule()
                    .fill(TeleGrabTheme.statusGreenBg)
                    .overlay(
                        Capsule()
                            .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                    )
            )
        } else {
            Button {
                selectedTab = .settings
            } label: {
                HStack(spacing: TeleGrabTheme.spaceXS + 2) {
                    Circle()
                        .fill(TeleGrabTheme.statusAmber)
                        .frame(width: 8, height: 8)
                    SwiftUI.Text("Sign In")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(TeleGrabTheme.statusAmber)
                        .lineLimit(1)
                }
                .padding(.horizontal, TeleGrabTheme.spaceMD)
                .padding(.vertical, TeleGrabTheme.spaceXS + 1)
                .background(
                    Capsule()
                        .fill(TeleGrabTheme.statusAmberBg)
                        .overlay(
                            Capsule()
                                .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                        )
                )
            }
            .buttonStyle(.plain)
        }
    }

    private var inputCard: some View {
        VStack(spacing: TeleGrabTheme.spaceMD) {
            // URL field with embedded Paste button
            HStack(spacing: TeleGrabTheme.spaceSM) {
                TextField(
                    "",
                    text: $urlText,
                    prompt: SwiftUI.Text("Paste t.me/... or https://... link here")
                        .foregroundColor(TeleGrabTheme.textTertiary)
                )
                .font(.system(size: 15, weight: .regular))
                .foregroundColor(TeleGrabTheme.textPrimary)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .focused($focusedField, equals: .url)
                .onSubmit {
                    triggerDownload()
                }

                Button {
                    pasteFromClipboard()
                } label: {
                    SwiftUI.Text("Paste")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(TeleGrabTheme.accentBlue)
                        .padding(.horizontal, TeleGrabTheme.spaceMD)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusXS, style: .continuous)
                                .fill(TeleGrabTheme.accentBlueTint)
                        )
                }
                .buttonStyle(.plain)
            }
            .frame(minHeight: 48)
            .padding(.leading, TeleGrabTheme.spaceMD)
            .padding(.trailing, TeleGrabTheme.spaceXS + 2)
            .background(
                RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                    .fill(TeleGrabTheme.surfaceInput)
                    .overlay(
                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                            .stroke(
                                focusedField == .url ? TeleGrabTheme.accentBlue : TeleGrabTheme.borderSubtle,
                                lineWidth: 1
                            )
                    )
            )

            // Custom filename input
            TextField(
                "",
                text: $customFilename,
                prompt: SwiftUI.Text("Custom filename (optional)")
                    .foregroundColor(TeleGrabTheme.textTertiary)
            )
            .font(.system(size: 15, weight: .regular))
            .foregroundColor(TeleGrabTheme.textPrimary)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.done)
            .focused($focusedField, equals: .customFilename)
            .frame(minHeight: 48)
            .padding(.horizontal, TeleGrabTheme.spaceMD)
            .background(
                RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                    .fill(TeleGrabTheme.surfaceInput)
                    .overlay(
                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                            .stroke(
                                focusedField == .customFilename ? TeleGrabTheme.accentBlue : TeleGrabTheme.borderSubtle,
                                lineWidth: 1
                            )
                    )
            )

            // Primary CTA
            Button {
                triggerDownload()
            } label: {
                HStack(spacing: TeleGrabTheme.spaceSM) {
                    if isSubmitting {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: "arrow.down.to.line")
                            .font(.system(size: 17, weight: .semibold))
                    }
                    SwiftUI.Text(ctaButtonTitle)
                        .font(.system(size: 15, weight: .semibold))
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 48)
                .background(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                        .fill(TeleGrabTheme.primaryBlue)
                )
            }
            .buttonStyle(.plain)
            .disabled(isSubmitting)
            .opacity(isSubmitting ? 0.8 : 1.0)

            if let errorMessage = activeErrorMessage {
                InlineBannerView(
                    message: errorMessage,
                    actionTitle: (manager.downloadErrorMessage != nil && !manager.authPhase.isAuthorized) ? "Open Settings" : nil,
                    onAction: {
                        selectedTab = .settings
                    },
                    onDismiss: {
                        manager.downloadErrorMessage = nil
                        httpManager.downloadErrorMessage = nil
                    }
                )
            }
        }
        .padding(TeleGrabTheme.spaceLG)
        .background(
            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusLG, style: .continuous)
                .fill(TeleGrabTheme.surfaceCard)
                .overlay(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusLG, style: .continuous)
                        .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                )
        )
    }

    private var activeSection: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceMD) {
            SectionHeaderRow(title: "ACTIVE", count: activeDownloadCount)

            if activeDownloadCount == 0 {
                EmptyStateCard(text: "No active downloads")
            } else {
                VStack(spacing: TeleGrabTheme.spaceMD) {
                    ForEach(httpManager.activeDownloads) { item in
                        ActiveDownloadCard(
                            fileName: item.fileName,
                            detailText: item.detailText,
                            progress: item.progress,
                            percentText: item.percentText,
                            isPaused: item.isPaused,
                            isPauseDisabled: item.phase == .assembling,
                            sourceBadge: .http(threads: item.threadCount, isRanged: item.isRanged),
                            onTogglePause: {
                                httpManager.togglePause(id: item.id)
                            },
                            onCancel: {
                                httpManager.cancelDownload(id: item.id)
                            }
                        )
                    }

                    ForEach(manager.activeDownloads) { item in
                        ActiveDownloadCard(
                            fileName: item.fileName,
                            detailText: item.detailText,
                            progress: item.progress,
                            percentText: item.percentText,
                            isPaused: item.isPaused,
                            isPauseDisabled: false,
                            sourceBadge: .telegram,
                            onTogglePause: {
                                Task {
                                    await manager.togglePause(fileId: item.fileId)
                                }
                            },
                            onCancel: {
                                Task {
                                    await manager.cancelDownload(fileId: item.fileId)
                                }
                            }
                        )
                    }
                }
            }
        }
    }

    private var completedSection: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceMD) {
            SectionHeaderRow(title: "COMPLETED", count: manager.completedDownloads.count)

            if manager.completedDownloads.isEmpty {
                EmptyStateCard(text: "Downloaded videos appear here and in the iOS Files app")
            } else {
                VStack(spacing: TeleGrabTheme.spaceMD) {
                    ForEach(manager.completedDownloads) { item in
                        CompletedDownloadCard(
                            item: item,
                            onTapContent: {
                                if item.isVideo {
                                    playingItem = item
                                } else {
                                    sharingItem = item
                                }
                            },
                            onOpenInFiles: {
                                sharingItem = item
                            },
                            onDelete: {
                                manager.deleteCompletedFile(item)
                            }
                        )
                    }
                }
            }
        }
    }

    private func pasteFromClipboard() {
        if let pasted = UIPasteboard.general.string, !pasted.isEmpty {
            urlText = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private func triggerDownload() {
        focusedField = nil
        manager.downloadErrorMessage = nil
        httpManager.downloadErrorMessage = nil

        let currentLink = urlText
        let currentName = customFilename
        let route = DownloadURLRouter.classify(currentLink)

        switch route {
        case .telegram(let tgLink):
            Task {
                await manager.startDownload(fromLink: tgLink, customFileName: currentName)
                if manager.downloadErrorMessage == nil {
                    urlText = ""
                    customFilename = ""
                }
            }

        case .http(let directURL):
            Task {
                await httpManager.startDownload(from: directURL, customFileName: currentName)
                if httpManager.downloadErrorMessage == nil {
                    urlText = ""
                    customFilename = ""
                }
            }

        case .invalid:
            httpManager.downloadErrorMessage = "Enter a valid t.me/... link or direct http:// / https:// file URL."
        }
    }
}

private struct SectionHeaderRow: View {
    let title: String
    let count: Int

    var body: some View {
        HStack {
            SwiftUI.Text(title)
                .font(.system(size: 12, weight: .medium))
                .tracking(0.6)
                .foregroundColor(TeleGrabTheme.textSecondary)
            Spacer()
            SwiftUI.Text("\(count)")
                .font(.system(size: 13, weight: .regular, design: .monospaced))
                .monospacedDigit()
                .foregroundColor(TeleGrabTheme.textSecondary)
        }
        .padding(.horizontal, TeleGrabTheme.spaceXS)
    }
}

private struct EmptyStateCard: View {
    let text: String

    var body: some View {
        SwiftUI.Text(text)
            .font(.system(size: 14, weight: .regular))
            .foregroundColor(TeleGrabTheme.textTertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(TeleGrabTheme.spaceLG)
            .background(
                RoundedRectangle(cornerRadius: TeleGrabTheme.radiusLG, style: .continuous)
                    .fill(TeleGrabTheme.surfaceCard)
                    .overlay(
                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusLG, style: .continuous)
                            .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                    )
            )
    }
}

private enum DownloadSourceBadge: Equatable {
    case telegram
    case http(threads: Int, isRanged: Bool)

    var label: String {
        switch self {
        case .telegram:
            return "TG"
        case .http(let threads, let isRanged):
            return (isRanged && threads > 1) ? "HTTP · \(threads)T" : "HTTP · 1T"
        }
    }

    var foregroundColor: Color {
        switch self {
        case .telegram:
            return TeleGrabTheme.accentBlue
        case .http:
            return TeleGrabTheme.statusGreen
        }
    }

    var backgroundColor: Color {
        switch self {
        case .telegram:
            return TeleGrabTheme.accentBlueTint
        case .http:
            return TeleGrabTheme.statusGreenBg
        }
    }
}

private struct SourceBadgePill: View {
    let badge: DownloadSourceBadge

    var body: some View {
        SwiftUI.Text(badge.label)
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundColor(badge.foregroundColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                Capsule()
                    .fill(badge.backgroundColor)
                    .overlay(
                        Capsule()
                            .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                    )
            )
            .fixedSize()
    }
}

private struct ActiveDownloadCard: View {
    let fileName: String
    let detailText: String
    let progress: Double
    let percentText: String
    let isPaused: Bool
    let isPauseDisabled: Bool
    let sourceBadge: DownloadSourceBadge
    let onTogglePause: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceMD) {
            HStack(alignment: .top, spacing: TeleGrabTheme.spaceSM) {
                VStack(alignment: .leading, spacing: TeleGrabTheme.spaceXS) {
                    SourceBadgePill(badge: sourceBadge)

                    SwiftUI.Text(fileName)
                        .font(.system(size: 16, weight: .semibold))
                        .tracking(-0.1)
                        .foregroundColor(TeleGrabTheme.textPrimary)
                        .lineLimit(2)
                        .truncationMode(.middle)

                    SwiftUI.Text(detailText)
                        .font(.system(size: 13, weight: .regular, design: .monospaced))
                        .monospacedDigit()
                        .foregroundColor(TeleGrabTheme.textSecondary)
                }

                Spacer(minLength: TeleGrabTheme.spaceSM)

                HStack(spacing: TeleGrabTheme.spaceXS) {
                    Button(action: onTogglePause) {
                        Image(systemName: isPaused ? "play.fill" : "pause.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(TeleGrabTheme.textPrimary)
                            .frame(width: 36, height: 36)
                            .background(
                                Circle()
                                    .fill(TeleGrabTheme.surfaceElevated)
                                    .overlay(
                                        Circle()
                                            .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(isPauseDisabled)
                    .opacity(isPauseDisabled ? 0.45 : 1.0)
                    .accessibilityLabel(isPaused ? "Resume download" : "Pause download")

                    Button(action: onCancel) {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(TeleGrabTheme.textSecondary)
                            .frame(width: 36, height: 36)
                            .background(
                                Circle()
                                    .fill(TeleGrabTheme.surfaceElevated)
                                    .overlay(
                                        Circle()
                                            .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cancel download")
                }
            }

            HStack(spacing: TeleGrabTheme.spaceMD) {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(TeleGrabTheme.surfaceElevated)
                            .frame(height: 8)

                        Capsule()
                            .fill(isPaused ? TeleGrabTheme.textSecondary : TeleGrabTheme.accentBlue)
                            .frame(
                                width: max(progress > 0 ? 8 : 0, geometry.size.width * progress),
                                height: 8
                            )
                            .animation(.easeOut(duration: 0.18), value: progress)
                    }
                }
                .frame(height: 8)

                SwiftUI.Text(percentText)
                    .font(.system(size: 13, weight: .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundColor(isPaused ? TeleGrabTheme.textSecondary : TeleGrabTheme.accentBlue)
                    .fixedSize()
            }
        }
        .padding(TeleGrabTheme.spaceLG)
        .background(
            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusLG, style: .continuous)
                .fill(TeleGrabTheme.surfaceCard)
                .overlay(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusLG, style: .continuous)
                        .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                )
        )
    }
}

private struct CompletedDownloadCard: View {
    let item: CompletedDownload
    let onTapContent: () -> Void
    let onOpenInFiles: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: TeleGrabTheme.spaceMD) {
            Button(action: onTapContent) {
                HStack(spacing: TeleGrabTheme.spaceMD) {
                    VideoThumbnailView(url: item.url, isVideo: item.isVideo)

                    VStack(alignment: .leading, spacing: TeleGrabTheme.spaceXS) {
                        SwiftUI.Text(item.fileName)
                            .font(.system(size: 16, weight: .semibold))
                            .tracking(-0.1)
                            .foregroundColor(TeleGrabTheme.textPrimary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .truncationMode(.middle)

                        SwiftUI.Text(item.metadataText)
                            .font(.system(size: 13, weight: .regular, design: .monospaced))
                            .monospacedDigit()
                            .foregroundColor(TeleGrabTheme.textSecondary)
                    }

                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onOpenInFiles) {
                SwiftUI.Text("Open in Files")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(TeleGrabTheme.accentBlue)
                    .padding(.horizontal, TeleGrabTheme.spaceMD)
                    .frame(minHeight: 36)
                    .background(
                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusXS, style: .continuous)
                            .fill(TeleGrabTheme.surfaceElevated)
                            .overlay(
                                RoundedRectangle(cornerRadius: TeleGrabTheme.radiusXS, style: .continuous)
                                    .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                            )
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(TeleGrabTheme.spaceMD)
        .background(
            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusLG, style: .continuous)
                .fill(TeleGrabTheme.surfaceCard)
                .overlay(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusLG, style: .continuous)
                        .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                )
        )
        .contextMenu {
            if item.isVideo {
                Button {
                    onTapContent()
                } label: {
                    Label("Play Video", systemImage: "play.fill")
                }
            }

            Button {
                onOpenInFiles()
            } label: {
                Label("Open in Files / Share", systemImage: "square.and.arrow.up")
            }

            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("Delete File", systemImage: "trash")
            }
        }
    }
}

// MARK: - Settings Tab

private struct SettingsTabView: View {
    @EnvironmentObject private var manager: TeleGrabManager

    @State private var phoneInput: String = ""
    @State private var codeInput: String = ""
    @State private var passwordInput: String = ""

    @State private var apiIdInput: String = ""
    @State private var apiHashInput: String = ""
    @State private var credentialsSavedFeedback: Bool = false
    @State private var credentialsValidationError: String?

    @State private var showResetSessionAlert: Bool = false
    @State private var showClearDownloadsAlert: Bool = false
    @FocusState private var focusedField: SettingsField?

    private enum SettingsField: Hashable {
        case phone
        case code
        case password
        case apiId
        case apiHash
    }

    var body: some View {
        VStack(spacing: 0) {
            topHeader

            ScrollView {
                VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSection) {
                    telegramAccountSection
                    apiCredentialsSection
                    storageSection
                }
                .padding(.horizontal, TeleGrabTheme.spaceLG)
                .padding(.top, TeleGrabTheme.spaceSM)
                .padding(.bottom, TeleGrabTheme.spaceXL)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(TeleGrabTheme.background)
        .onAppear {
            syncStoredCredentialsToInputs()
            manager.refreshCompletedFiles()
        }
        .alert("Log Out & Reset Session?", isPresented: $showResetSessionAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Log Out / Reset Session", role: .destructive) {
                phoneInput = ""
                codeInput = ""
                passwordInput = ""
                Task {
                    await manager.logOutAndResetSession()
                }
            }
        } message: {
            SwiftUI.Text("This signs out of Telegram and permanently deletes the local TDLib session folder.")
        }
        .alert("Clear All Downloads?", isPresented: $showClearDownloadsAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Clear All Downloads", role: .destructive) {
                manager.clearAllDownloads()
            }
        } message: {
            SwiftUI.Text("This deletes all downloaded media files in the Documents folder while preserving your Telegram session.")
        }
    }

    private var topHeader: some View {
        HStack {
            SwiftUI.Text("Settings")
                .font(.system(size: 30, weight: .bold))
                .tracking(-0.4)
                .foregroundColor(TeleGrabTheme.textPrimary)
            Spacer()
        }
        .padding(.horizontal, TeleGrabTheme.spaceLG)
        .padding(.top, TeleGrabTheme.spaceXL)
        .padding(.bottom, TeleGrabTheme.spaceMD)
        .background(TeleGrabTheme.background)
    }

    private var telegramAccountSection: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSM) {
            settingsSectionHeading("TELEGRAM ACCOUNT")

            VStack(spacing: 0) {
                if manager.authPhase.isAuthorized {
                    // Phone Number Status Row
                    HStack(spacing: TeleGrabTheme.spaceMD) {
                        HStack(spacing: TeleGrabTheme.spaceSM) {
                            Circle()
                                .fill(TeleGrabTheme.statusGreen)
                                .frame(width: 8, height: 8)
                            SwiftUI.Text("Phone Number")
                                .font(.system(size: 15, weight: .regular))
                                .foregroundColor(TeleGrabTheme.textPrimary)
                        }
                        Spacer()
                        SwiftUI.Text(manager.connectedPhoneNumber.isEmpty ? "Connected" : manager.connectedPhoneNumber)
                            .font(.system(size: 13, weight: .regular, design: .monospaced))
                            .monospacedDigit()
                            .foregroundColor(TeleGrabTheme.textSecondary)
                    }
                    .padding(.horizontal, TeleGrabTheme.spaceLG)
                    .padding(.vertical, TeleGrabTheme.spaceMD)

                    cardDivider

                    // Log Out / Reset Session Destructive Action
                    DestructiveCardButton(
                        title: "Log Out / Reset Session",
                        isDisabled: manager.isAuthBusy
                    ) {
                        showResetSessionAlert = true
                    }
                    .padding(TeleGrabTheme.spaceMD)
                } else {
                    // Status Row when signing in
                    HStack(spacing: TeleGrabTheme.spaceMD) {
                        HStack(spacing: TeleGrabTheme.spaceSM) {
                            Circle()
                                .fill(manager.authPhase == .needsCredentials ? TeleGrabTheme.textTertiary : TeleGrabTheme.statusAmber)
                                .frame(width: 8, height: 8)
                            SwiftUI.Text("Status")
                                .font(.system(size: 15, weight: .regular))
                                .foregroundColor(TeleGrabTheme.textPrimary)
                        }
                        Spacer()
                        SwiftUI.Text(manager.authPhase.statusTitle)
                            .font(.system(size: 13, weight: .regular, design: .monospaced))
                            .foregroundColor(TeleGrabTheme.textSecondary)
                    }
                    .padding(.horizontal, TeleGrabTheme.spaceLG)
                    .padding(.vertical, TeleGrabTheme.spaceMD)

                    cardDivider

                    VStack(alignment: .leading, spacing: TeleGrabTheme.spaceMD) {
                        authFlowContent

                        if let authError = manager.authErrorMessage {
                            InlineBannerView(
                                message: authError,
                                actionTitle: nil,
                                onAction: nil,
                                onDismiss: {
                                    manager.authErrorMessage = nil
                                }
                            )
                        }
                    }
                    .padding(TeleGrabTheme.spaceLG)

                    if manager.authPhase != .needsCredentials {
                        cardDivider

                        DestructiveCardButton(
                            title: "Log Out / Reset Session",
                            isDisabled: manager.isAuthBusy
                        ) {
                            showResetSessionAlert = true
                        }
                        .padding(TeleGrabTheme.spaceMD)
                    }
                }
            }
            .groupedCardStyle()
        }
    }

    @ViewBuilder
    private var authFlowContent: some View {
        switch manager.authPhase {
        case .needsCredentials:
            SwiftUI.Text("Save your Telegram API ID and API Hash from my.telegram.org below to begin signing in.")
                .font(.system(size: 13, weight: .regular))
                .foregroundColor(TeleGrabTheme.textSecondary)

        case .initializing, .loggingOut:
            HStack(spacing: TeleGrabTheme.spaceSM + 2) {
                ProgressView()
                    .tint(TeleGrabTheme.accentBlue)
                SwiftUI.Text(manager.authPhase == .loggingOut ? "Closing Telegram session..." : "Connecting to Telegram...")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundColor(TeleGrabTheme.textSecondary)
            }

        case .waitPhoneNumber:
            VStack(alignment: .leading, spacing: TeleGrabTheme.spaceMD) {
                TextField(
                    "",
                    text: $phoneInput,
                    prompt: SwiftUI.Text("+1 415 890 4312")
                        .foregroundColor(TeleGrabTheme.textTertiary)
                )
                .font(.system(size: 15, weight: .regular, design: .monospaced))
                .foregroundColor(TeleGrabTheme.textPrimary)
                .keyboardType(.phonePad)
                .textContentType(.telephoneNumber)
                .focused($focusedField, equals: .phone)
                .frame(minHeight: 48)
                .padding(.horizontal, TeleGrabTheme.spaceMD)
                .background(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                        .fill(TeleGrabTheme.surfaceInput)
                        .overlay(
                            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                                .stroke(
                                    focusedField == .phone ? TeleGrabTheme.accentBlue : TeleGrabTheme.borderSubtle,
                                    lineWidth: 1
                                )
                        )
                )

                PrimaryActionButton(
                    title: "Send Verification Code",
                    isLoading: manager.isAuthBusy
                ) {
                    focusedField = nil
                    let phone = phoneInput
                    Task {
                        await manager.submitPhoneNumber(phone)
                    }
                }
            }

        case .waitCode(let phoneHint):
            VStack(alignment: .leading, spacing: TeleGrabTheme.spaceMD) {
                SwiftUI.Text("Enter the login code sent to \(phoneHint.isEmpty ? "your Telegram app" : phoneHint).")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundColor(TeleGrabTheme.textSecondary)

                TextField(
                    "",
                    text: $codeInput,
                    prompt: SwiftUI.Text("Verification code")
                        .foregroundColor(TeleGrabTheme.textTertiary)
                )
                .font(.system(size: 15, weight: .regular, design: .monospaced))
                .foregroundColor(TeleGrabTheme.textPrimary)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .focused($focusedField, equals: .code)
                .frame(minHeight: 48)
                .padding(.horizontal, TeleGrabTheme.spaceMD)
                .background(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                        .fill(TeleGrabTheme.surfaceInput)
                        .overlay(
                            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                                .stroke(
                                    focusedField == .code ? TeleGrabTheme.accentBlue : TeleGrabTheme.borderSubtle,
                                    lineWidth: 1
                                )
                        )
                )

                PrimaryActionButton(
                    title: "Verify Code",
                    isLoading: manager.isAuthBusy
                ) {
                    focusedField = nil
                    let code = codeInput
                    Task {
                        await manager.submitAuthCode(code)
                    }
                }
            }

        case .waitPassword(let passwordHint):
            VStack(alignment: .leading, spacing: TeleGrabTheme.spaceMD) {
                SwiftUI.Text(
                    passwordHint.isEmpty
                        ? "Enter your Telegram two-step verification password."
                        : "Two-step verification password (Hint: \(passwordHint))."
                )
                .font(.system(size: 13, weight: .regular))
                .foregroundColor(TeleGrabTheme.textSecondary)

                SecureField(
                    "",
                    text: $passwordInput,
                    prompt: SwiftUI.Text("2FA password")
                        .foregroundColor(TeleGrabTheme.textTertiary)
                )
                .font(.system(size: 15, weight: .regular))
                .foregroundColor(TeleGrabTheme.textPrimary)
                .textContentType(.password)
                .focused($focusedField, equals: .password)
                .frame(minHeight: 48)
                .padding(.horizontal, TeleGrabTheme.spaceMD)
                .background(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                        .fill(TeleGrabTheme.surfaceInput)
                        .overlay(
                            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                                .stroke(
                                    focusedField == .password ? TeleGrabTheme.accentBlue : TeleGrabTheme.borderSubtle,
                                    lineWidth: 1
                                )
                        )
                )

                PrimaryActionButton(
                    title: "Unlock Account",
                    isLoading: manager.isAuthBusy
                ) {
                    focusedField = nil
                    let pwd = passwordInput
                    Task {
                        await manager.submitPassword(pwd)
                    }
                }
            }

        case .ready:
            EmptyView()
        }
    }

    private var apiCredentialsSection: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSM) {
            settingsSectionHeading("API CREDENTIALS")

            VStack(spacing: 0) {
                // API ID Row
                HStack(spacing: TeleGrabTheme.spaceMD) {
                    SwiftUI.Text("API ID")
                        .font(.system(size: 15, weight: .regular))
                        .foregroundColor(TeleGrabTheme.textPrimary)
                        .fixedSize()

                    TextField(
                        "",
                        text: $apiIdInput,
                        prompt: SwiftUI.Text("Enter API ID")
                            .foregroundColor(TeleGrabTheme.textTertiary)
                    )
                    .font(.system(size: 13, weight: .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundColor(focusedField == .apiId ? TeleGrabTheme.textPrimary : TeleGrabTheme.textSecondary)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numberPad)
                    .focused($focusedField, equals: .apiId)
                }
                .padding(.horizontal, TeleGrabTheme.spaceLG)
                .padding(.vertical, TeleGrabTheme.spaceMD)

                cardDivider

                // API Hash Row (Masked)
                HStack(spacing: TeleGrabTheme.spaceMD) {
                    SwiftUI.Text("API Hash")
                        .font(.system(size: 15, weight: .regular))
                        .foregroundColor(TeleGrabTheme.textPrimary)
                        .fixedSize()

                    SecureField(
                        "",
                        text: $apiHashInput,
                        prompt: SwiftUI.Text("Enter API Hash")
                            .foregroundColor(TeleGrabTheme.textTertiary)
                    )
                    .font(.system(size: 13, weight: .regular, design: .monospaced))
                    .foregroundColor(focusedField == .apiHash ? TeleGrabTheme.textPrimary : TeleGrabTheme.textSecondary)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .apiHash)
                }
                .padding(.horizontal, TeleGrabTheme.spaceLG)
                .padding(.vertical, TeleGrabTheme.spaceMD)

                cardDivider

                VStack(spacing: TeleGrabTheme.spaceSM) {
                    if let validationError = credentialsValidationError {
                        InlineBannerView(
                            message: validationError,
                            actionTitle: nil,
                            onAction: nil,
                            onDismiss: {
                                credentialsValidationError = nil
                            }
                        )
                    }

                    PrimaryActionButton(
                        title: credentialsSavedFeedback ? "Saved" : "Save",
                        isLoading: false
                    ) {
                        saveCredentialsTapped()
                    }
                }
                .padding(TeleGrabTheme.spaceMD)
            }
            .groupedCardStyle()
        }
    }

    private var storageSection: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSM) {
            settingsSectionHeading("STORAGE")

            VStack(spacing: 0) {
                HStack(spacing: TeleGrabTheme.spaceMD) {
                    SwiftUI.Text("Used in Files App")
                        .font(.system(size: 15, weight: .regular))
                        .foregroundColor(TeleGrabTheme.textPrimary)

                    Spacer()

                    SwiftUI.Text(TeleGrabFormatters.formatBytes(manager.totalStorageBytes, zeroAsGB: true))
                        .font(.system(size: 13, weight: .regular, design: .monospaced))
                        .monospacedDigit()
                        .foregroundColor(TeleGrabTheme.textSecondary)
                }
                .padding(.horizontal, TeleGrabTheme.spaceLG)
                .padding(.vertical, TeleGrabTheme.spaceMD)

                cardDivider

                DestructiveCardButton(
                    title: "Clear All Downloads",
                    isDisabled: false
                ) {
                    showClearDownloadsAlert = true
                }
                .padding(TeleGrabTheme.spaceMD)
            }
            .groupedCardStyle()
        }
    }

    private var cardDivider: some View {
        Rectangle()
            .fill(TeleGrabTheme.borderSubtle)
            .frame(height: 1)
    }

    private func settingsSectionHeading(_ text: String) -> some View {
        SwiftUI.Text(text)
            .font(.system(size: 12, weight: .medium))
            .tracking(0.6)
            .foregroundColor(TeleGrabTheme.textSecondary)
            .padding(.horizontal, TeleGrabTheme.spaceXS)
    }

    private func syncStoredCredentialsToInputs() {
        if manager.apiId > 0 && apiIdInput.isEmpty {
            apiIdInput = String(manager.apiId)
        }
        if !manager.apiHash.isEmpty && apiHashInput.isEmpty {
            apiHashInput = manager.apiHash
        }
    }

    private func saveCredentialsTapped() {
        focusedField = nil
        credentialsValidationError = nil

        let trimmedId = apiIdInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHash = apiHashInput.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let parsedId = Int32(trimmedId), parsedId > 0, !trimmedHash.isEmpty else {
            credentialsValidationError = TeleGrabError.invalidCredentials.localizedDescription
            return
        }

        manager.saveCredentials(apiId: parsedId, apiHash: trimmedHash)
        credentialsSavedFeedback = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            credentialsSavedFeedback = false
        }
    }
}

// MARK: - Shared UI Components

private struct PrimaryActionButton: View {
    let title: String
    let isLoading: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: TeleGrabTheme.spaceSM) {
                if isLoading {
                    ProgressView()
                        .tint(.white)
                }
                SwiftUI.Text(title)
                    .font(.system(size: 15, weight: .semibold))
            }
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 48)
            .background(
                RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                    .fill(TeleGrabTheme.primaryBlue)
            )
        }
        .buttonStyle(.plain)
        .disabled(isLoading)
        .opacity(isLoading ? 0.8 : 1.0)
    }
}

private struct DestructiveCardButton: View {
    let title: String
    let isDisabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            SwiftUI.Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(TeleGrabTheme.destructive)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 44)
                .background(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                        .fill(TeleGrabTheme.destructiveBg)
                        .overlay(
                            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                                .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                        )
                )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.6 : 1.0)
    }
}

private struct InlineBannerView: View {
    let message: String
    let actionTitle: String?
    let onAction: (() -> Void)?
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: TeleGrabTheme.spaceSM) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(TeleGrabTheme.destructive)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: TeleGrabTheme.spaceXS) {
                SwiftUI.Text(message)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(TeleGrabTheme.destructive)
                    .fixedSize(horizontal: false, vertical: true)

                if let actionTitle, let onAction {
                    Button(actionTitle, action: onAction)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(TeleGrabTheme.accentBlue)
                        .buttonStyle(.plain)
                }
            }

            Spacer(minLength: 4)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(TeleGrabTheme.textSecondary)
                    .padding(4)
            }
            .buttonStyle(.plain)
        }
        .padding(TeleGrabTheme.spaceMD)
        .background(
            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                .fill(TeleGrabTheme.destructiveBg)
                .overlay(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                        .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                )
        )
    }
}

private extension View {
    func groupedCardStyle() -> some View {
        self
            .background(TeleGrabTheme.surfaceCard)
            .clipShape(RoundedRectangle(cornerRadius: TeleGrabTheme.radiusLG, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: TeleGrabTheme.radiusLG, style: .continuous)
                    .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
            )
    }
}

// MARK: - Media Thumbnails, AVPlayer & UIActivityViewController Bridges

private struct VideoThumbnailView: View {
    let url: URL
    let isVideo: Bool

    @State private var thumbnail: UIImage?
    private static let cache = NSCache<NSURL, UIImage>()

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                .fill(TeleGrabTheme.surfaceElevated)
                .overlay(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                        .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                )

            if let thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous))
                    .overlay(
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 20))
                            .foregroundColor(.white.opacity(0.9))
                            .shadow(radius: 3)
                    )
            } else {
                Image(systemName: isVideo ? "film" : "doc.fill")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundColor(TeleGrabTheme.textSecondary)
            }
        }
        .frame(width: 56, height: 56)
        .task(id: url) {
            await loadThumbnailIfNeeded()
        }
    }

    private func loadThumbnailIfNeeded() async {
        guard isVideo else { return }
        if let cached = Self.cache.object(forKey: url as NSURL) {
            thumbnail = cached
            return
        }

        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 140, height: 140)

        let candidateTimes = [
            CMTime(seconds: 1.0, preferredTimescale: 600),
            CMTime.zero
        ]

        for time in candidateTimes {
            if let result = try? await generator.image(at: time) {
                let image = UIImage(cgImage: result.image)
                Self.cache.setObject(image, forKey: url as NSURL)
                await MainActor.run {
                    self.thumbnail = image
                }
                return
            }
        }
    }
}

private struct VideoPlayerSheet: View {
    let item: CompletedDownload
    let onShare: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: TeleGrabTheme.spaceMD) {
                Button("Done") {
                    dismiss()
                }
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(TeleGrabTheme.iosAccentBlue)

                Spacer()

                SwiftUI.Text(item.fileName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(TeleGrabTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                Button(action: onShare) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundColor(TeleGrabTheme.iosAccentBlue)
                }
                .accessibilityLabel("Open in Files")
            }
            .padding(.horizontal, TeleGrabTheme.spaceLG)
            .padding(.vertical, TeleGrabTheme.spaceMD)
            .background(TeleGrabTheme.tabBar)

            VideoPlayer(player: player)
                .ignoresSafeArea(edges: .bottom)
        }
        .background(TeleGrabTheme.background.ignoresSafeArea())
        .onAppear {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
            let avPlayer = AVPlayer(url: item.url)
            self.player = avPlayer
            avPlayer.play()
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - Preview

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
            .environmentObject(TeleGrabManager())
            .environmentObject(MultiThreadDownloadManager())
            .preferredColorScheme(.dark)
    }
}
