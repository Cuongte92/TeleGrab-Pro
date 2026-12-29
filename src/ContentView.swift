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
import BackgroundTasks
import CommonCrypto
import Foundation
import SwiftUI
import TDLibKit
import UIKit
import UniformTypeIdentifiers
import WebKit

// MARK: - Background Configuration & Keep-Alive

enum TeleGrabBackgroundConfig {
    static let httpSessionIdentifier = "com.telegrab.pro.http.background"
    static let processingTaskIdentifier = "com.telegrab.pro.download.processing"
}

@MainActor
private final class BackgroundTaskSlot {
    private var taskID: UIBackgroundTaskIdentifier = .invalid

    var isActive: Bool {
        taskID != .invalid
    }

    func set(_ newID: UIBackgroundTaskIdentifier) {
        let previous = taskID
        taskID = newID
        if previous != .invalid && previous != newID {
            UIApplication.shared.endBackgroundTask(previous)
        }
    }

    func end() {
        let current = taskID
        taskID = .invalid
        if current != .invalid {
            UIApplication.shared.endBackgroundTask(current)
        }
    }
}

@MainActor
final class BackgroundKeepAliveManager {
    static let shared = BackgroundKeepAliveManager()

    private var activeReasons: Set<String> = []
    private var isSuspendedForPlayback: Bool = false
    private var audioPlayer: AVAudioPlayer?
    private let backgroundTaskSlot = BackgroundTaskSlot()
    private var interruptionObserver: NSObjectProtocol?

    private init() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                let type = AVAudioSession.InterruptionType(rawValue: rawType),
                type == .ended
            else {
                return
            }
            Task { @MainActor [weak self] in
                self?.updatePlaybackState()
            }
        }
    }

    func setActive(_ active: Bool, reason: String) {
        if active {
            activeReasons.insert(reason)
        } else {
            activeReasons.remove(reason)
        }
        updatePlaybackState()
        if activeReasons.isEmpty {
            endExtendedBackgroundTask()
        }
    }

    func suspendForMediaPlayback(_ suspended: Bool) {
        isSuspendedForPlayback = suspended
        updatePlaybackState()
    }

    func beginExtendedBackgroundTaskIfNeeded() {
        guard !activeReasons.isEmpty, !backgroundTaskSlot.isActive else { return }
        let slot = backgroundTaskSlot
        let taskID = UIApplication.shared.beginBackgroundTask(withName: "TeleGrabBackgroundKeepAlive") {
            Task { @MainActor in
                slot.end()
            }
        }
        slot.set(taskID)
    }

    func endExtendedBackgroundTask() {
        backgroundTaskSlot.end()
    }

    func scheduleProcessingTaskIfNeeded() {
        guard ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" else {
            return
        }
        let request = BGProcessingTaskRequest(identifier: TeleGrabBackgroundConfig.processingTaskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = Foundation.Date(timeIntervalSinceNow: 15)
        try? BGTaskScheduler.shared.submit(request)
    }

    private func updatePlaybackState() {
        if activeReasons.isEmpty || isSuspendedForPlayback {
            audioPlayer?.stop()
            audioPlayer = nil
            if activeReasons.isEmpty && !isSuspendedForPlayback {
                try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            }
            return
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            if audioPlayer == nil {
                let wavData = Self.makeSilentWAVData()
                let player = try AVAudioPlayer(data: wavData, fileTypeHint: AVFileType.wav.rawValue)
                player.numberOfLoops = -1
                player.volume = 0.0
                player.prepareToPlay()
                audioPlayer = player
            }
            if audioPlayer?.isPlaying == false {
                audioPlayer?.play()
            }
        } catch {
            // Best-effort keep-alive; URLSession background transfers remain managed by the OS.
        }
    }

    private static func makeSilentWAVData(sampleRate: UInt32 = 8000, durationSeconds: UInt32 = 1) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let blockAlign: UInt16 = numChannels * (bitsPerSample / 8)
        let byteRate: UInt32 = sampleRate * UInt32(blockAlign)
        let dataSize: UInt32 = sampleRate * durationSeconds * UInt32(blockAlign)
        let chunkSize: UInt32 = 36 + dataSize

        var data = Data(capacity: Int(44 + dataSize))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: Array("RIFF".utf8))
        appendLE(chunkSize)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(numChannels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: Array("data".utf8))
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}

@MainActor
final class TeleGrabAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        _ = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: TeleGrabBackgroundConfig.processingTaskIdentifier,
            using: nil
        ) { task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                MultiThreadDownloadManager.shared.handleBackgroundProcessingTask(processingTask)
            }
        }
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        MultiThreadDownloadManager.shared.handleBackgroundSessionEvents(
            identifier: identifier,
            completionHandler: completionHandler
        )
    }
}

// MARK: - App Entry Point

struct CapturedColabMetadata: Equatable {
    let urlString: String
    let filename: String?
    let referer: String?
    let userAgent: String?
}

@MainActor
final class DownloaderDraftStore: ObservableObject {
    @Published var urlText: String = ""
    @Published var customFilename: String = ""
    @Published var customAESKeyURL: String = ""
    @Published var capturedMetadataByURL: [String: CapturedColabMetadata] = [:]

    func clearAll() {
        urlText = ""
        customFilename = ""
        customAESKeyURL = ""
    }

    func clearIfUnchanged(url: String, filename: String, aesKey: String) {
        if urlText == url {
            urlText = ""
        }
        if customFilename == filename {
            customFilename = ""
        }
        if customAESKeyURL == aesKey {
            customAESKeyURL = ""
        }
    }

    func rememberCapturedMetadata(url: String, filename: String?, referer: String?, userAgent: String?) {
        let key = DownloadURLRouter.cleanInput(url)
        guard !key.isEmpty else { return }

        let cleanOptional: (String?) -> String? = { value in
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }

        let entry = CapturedColabMetadata(
            urlString: key,
            filename: cleanOptional(filename),
            referer: cleanOptional(referer),
            userAgent: cleanOptional(userAgent)
        )
        capturedMetadataByURL[key] = entry
        if capturedMetadataByURL.count > 100 {
            let overflowKeys = Array(capturedMetadataByURL.keys).prefix(capturedMetadataByURL.count - 100)
            for overflowKey in overflowKeys {
                capturedMetadataByURL.removeValue(forKey: overflowKey)
            }
        }
    }

    func capturedMetadata(for rawURL: String) -> CapturedColabMetadata? {
        let key = DownloadURLRouter.cleanInput(rawURL)
        guard !key.isEmpty else { return nil }
        return capturedMetadataByURL[key]
    }
}

@main
struct TeleGrabApp: App {
    @UIApplicationDelegateAdaptor(TeleGrabAppDelegate.self) private var appDelegate
    @StateObject private var manager = TeleGrabManager()
    @StateObject private var httpManager = MultiThreadDownloadManager.shared
    @StateObject private var hlsManager = HLSDownloadManager.shared
    @StateObject private var webController = WebBrowserController()
    @StateObject private var downloaderDraft = DownloaderDraftStore()
    @StateObject private var remoteService = RemoteServerService.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(manager)
                .environmentObject(httpManager)
                .environmentObject(hlsManager)
                .environmentObject(webController)
                .environmentObject(downloaderDraft)
                .environmentObject(remoteService)
                .preferredColorScheme(.dark)
                .tint(TeleGrabTheme.accentBlue)
                .onChange(of: scenePhase) { newPhase in
                    if newPhase == .active {
                        manager.refreshCompletedFiles()
                        httpManager.synchronizeWithBackgroundSession(isInitialRestore: false)
                        hlsManager.synchronizeActiveDownloads()
                    } else if newPhase == .background {
                        httpManager.handleDidEnterBackground()
                        hlsManager.handleDidEnterBackground()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
                    manager.prepareForTermination()
                    httpManager.prepareForTermination()
                    hlsManager.prepareForTermination()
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

    private static let invalidFileNameCharacterSet = CharacterSet(charactersIn: "/\\:*?\"<>|\0\n\r\t")

    static func stripInvalidFileNameCharacters(_ rawName: String) -> String {
        let filtered = rawName.unicodeScalars.filter { !invalidFileNameCharacterSet.contains($0) }
        return String(String.UnicodeScalarView(filtered))
    }

    static func sanitizeFileName(_ rawName: String) -> String {
        var cleaned = stripInvalidFileNameCharacters(rawName)
        cleaned = cleaned.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        let dotSet = CharacterSet(charactersIn: ".")
        while !cleaned.isEmpty {
            let trimmedDots = cleaned
                .trimmingCharacters(in: dotSet)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedDots == cleaned {
                break
            }
            cleaned = trimmedDots
        }
        return cleaned
    }

    private static func stripKnownVideoSuffixes(from raw: String, targetExtension: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffixes = Array(Set([targetExtension.lowercased(), "m3u8", "ts", "m4s"]))
        var didStrip = true
        while didStrip {
            didStrip = false
            let lower = value.lowercased()
            for suffix in suffixes where !suffix.isEmpty {
                let dotSuffix = ".\(suffix)"
                if lower.hasSuffix(dotSuffix) {
                    value = String(value.dropLast(dotSuffix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    didStrip = true
                    break
                }
            }
        }
        return value
    }

    static func defaultEditableStem(from fileName: String, requiredExtension: String) -> String {
        let cleanExt = stripInvalidFileNameCharacters(requiredExtension)
            .trimmingCharacters(in: CharacterSet(charactersIn: ". \t\n\r"))
            .lowercased()
        let targetExt = cleanExt.isEmpty ? "mp4" : cleanExt
        let stripped = stripInvalidFileNameCharacters(fileName)
        let withoutExt = stripKnownVideoSuffixes(from: stripped, targetExtension: targetExt)
        return sanitizeFileName(withoutExt)
    }

    static func resolvedDownloadFileName(
        customInput: String,
        defaultFileName: String,
        requiredExtension: String
    ) -> String {
        let cleanExt = stripInvalidFileNameCharacters(requiredExtension)
            .trimmingCharacters(in: CharacterSet(charactersIn: ". \t\n\r"))
            .lowercased()
        let targetExt = cleanExt.isEmpty ? "mp4" : cleanExt

        let customStripped = stripInvalidFileNameCharacters(customInput)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let customStem = sanitizeFileName(stripKnownVideoSuffixes(from: customStripped, targetExtension: targetExt))
        if !customStem.isEmpty {
            return "\(customStem).\(targetExt)"
        }

        let defaultStripped = stripInvalidFileNameCharacters(defaultFileName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let defaultStem = sanitizeFileName(stripKnownVideoSuffixes(from: defaultStripped, targetExtension: targetExt))
        if !defaultStem.isEmpty {
            return "\(defaultStem).\(targetExt)"
        }

        return "video.\(targetExt)"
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

    private static let reservedDocumentEntries: Set<String> = [
        "tdlib",
        WebHistoryStore.historyFileName,
        WebUserscriptManager.directoryName
    ]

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
            if Self.reservedDocumentEntries.contains(url.lastPathComponent) {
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

        for url in items where !Self.reservedDocumentEntries.contains(url.lastPathComponent) {
            try? FileManager.default.removeItem(at: url)
        }

        refreshCompletedFiles()
    }
}

// MARK: - URL Auto-Detection Router

enum DownloadLinkRoute: Equatable {
    case telegram(String)
    case hls(URL)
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

    private static let wrappingQuotes = CharacterSet(charactersIn: "\"'`“”‘’<>")

    static func cleanInput(_ rawInput: String) -> String {
        var current = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        while !current.isEmpty {
            let trimmed = current
                .trimmingCharacters(in: wrappingQuotes)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == current {
                break
            }
            current = trimmed
        }
        return current
    }

    static func isHLSURL(_ url: URL) -> Bool {
        if url.pathExtension.lowercased() == "m3u8" {
            return true
        }
        let lowerPath = url.path.lowercased()
        if lowerPath.contains(".m3u8") {
            return true
        }
        let lowerFull = url.absoluteString.lowercased()
        return lowerFull.contains(".m3u8")
    }

    static func classify(_ rawInput: String) -> DownloadLinkRoute {
        let trimmed = cleanInput(rawInput)
        guard !trimmed.isEmpty else { return .invalid }

        // Check Telegram hosts first (supports scheme-less t.me/... like TelegramLinkParser)
        let tgCandidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        if let components = URLComponents(string: tgCandidate),
           let host = components.host?.lowercased(),
           telegramHosts.contains(host) {
            return .telegram(trimmed)
        }

        // Direct HTTP / HTTPS or HLS (.m3u8) URL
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
        if isHLSURL(url) {
            return .hls(url)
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
    static let shared = MultiThreadDownloadManager()

    static let maxThreads: Int = 16
    static let multiThreadMinBytes: Int64 = 1_048_576
    static let assemblyBufferBytes: Int = 1_048_576
    private static let maxSegmentRetries: Int = 5

    @Published var activeDownloads: [HTTPActiveDownload] = []
    @Published var isPreparingLink: Bool = false
    @Published var downloadErrorMessage: String?

    var onDownloadCompleted: (() -> Void)?

    private struct ChunkTaskInfo: Sendable {
        let downloadID: UUID
        let segment: Int
    }

    private struct PersistedChunkRange: Codable {
        let start: Int64
        let end: Int64
    }

    private struct PersistedHTTPDownload: Codable {
        let id: UUID
        let sourceURL: URL
        let effectiveURL: URL
        let fileName: String
        let hasCustomFileName: Bool
        let requestHeaders: [String: String]?
        let totalBytes: Int64
        let expectedBytes: Int64?
        let validatorETag: String?
        let threadCount: Int
        let isRanged: Bool
        let isPaused: Bool
        let segmentCount: Int
        let ranges: [String: PersistedChunkRange]
        let finishedSegments: [String: String]
        let completedSegmentBytes: Int64
    }

    nonisolated private static func parseTaskDescription(_ description: String?) -> ChunkTaskInfo? {
        guard let description, !description.isEmpty else { return nil }
        let parts = description.split(separator: ":")
        guard parts.count >= 2,
              let downloadID = UUID(uuidString: String(parts[0])),
              let segment = Int(parts[1]),
              segment >= 0
        else {
            return nil
        }
        return ChunkTaskInfo(downloadID: downloadID, segment: segment)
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
        let isPreview = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
        let config: URLSessionConfiguration
        if isPreview {
            config = URLSessionConfiguration.default
        } else {
            config = URLSessionConfiguration.background(withIdentifier: TeleGrabBackgroundConfig.httpSessionIdentifier)
            config.isDiscretionary = false
            config.sessionSendsLaunchEvents = true
        }
        config.httpMaximumConnectionsPerHost = Self.maxThreads
        config.waitsForConnectivity = true
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForResource = 60 * 60 * 24
        config.allowsCellularAccess = true
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private var taskInfoByTaskID: [Int: ChunkTaskInfo] = [:]
    private var tasksByTaskID: [Int: URLSessionDownloadTask] = [:]
    private var effectiveURLByID: [UUID: URL] = [:]
    private var hasCustomFileNameByID: [UUID: Bool] = [:]
    private var requestHeadersByID: [UUID: [String: String]] = [:]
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
    private var resumeDataByID: [UUID: Data] = [:]
    private var assemblingIDs: Set<UUID> = []
    private var fallbackInProgressIDs: Set<UUID> = []
    private var cancelledIDs: Set<UUID> = []
    private var reservedDestinationPaths: Set<String> = []
    private var backgroundCompletionHandlers: [String: () -> Void] = [:]
    private var pendingDidFinishBackgroundIdentifiers: Set<String> = []

    var documentsDirectoryURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    nonisolated private static var backgroundStorageRootURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return appSupport.appendingPathComponent("TeleGrabBackgroundHTTP", isDirectory: true)
    }

    var tempRootDirectoryURL: URL {
        Self.backgroundStorageRootURL.appendingPathComponent("chunks", isDirectory: true)
    }

    nonisolated private static var incomingStagingDirectoryURL: URL {
        backgroundStorageRootURL.appendingPathComponent("incoming", isDirectory: true)
    }

    private var persistedStateFileURL: URL {
        Self.backgroundStorageRootURL.appendingPathComponent("state.json")
    }

    override init() {
        super.init()
        prepareStorageDirectories()
        restorePersistedState()
        pruneOrphanedStorage()
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" {
            _ = downloadSession
            synchronizeWithBackgroundSession(isInitialRestore: true)
        }
    }

    private func prepareStorageDirectories() {
        let fm = FileManager.default
        var rootURL = Self.backgroundStorageRootURL
        try? fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try? fm.createDirectory(at: tempRootDirectoryURL, withIntermediateDirectories: true)
        try? fm.createDirectory(at: Self.incomingStagingDirectoryURL, withIntermediateDirectories: true)
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? rootURL.setResourceValues(resourceValues)
    }

    private func pruneOrphanedStorage() {
        let fm = FileManager.default
        let activeIDStrings = Set(activeDownloads.map { $0.id.uuidString })
        if let chunkDirs = try? fm.contentsOfDirectory(
            at: tempRootDirectoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            for dir in chunkDirs where !activeIDStrings.contains(dir.lastPathComponent) {
                try? fm.removeItem(at: dir)
            }
        }

        let cutoff = Foundation.Date(timeIntervalSinceNow: -6 * 60 * 60)
        if let stagedFiles = try? fm.contentsOfDirectory(
            at: Self.incomingStagingDirectoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for file in stagedFiles {
                let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
                let fileDate = values?.contentModificationDate ?? values?.creationDate ?? Foundation.Date.distantPast
                if fileDate < cutoff {
                    try? fm.removeItem(at: file)
                }
            }
        }
    }

    private func persistState() {
        prepareStorageDirectories()
        let snapshots: [PersistedHTTPDownload] = activeDownloads.map { item in
            let id = item.id
            let encodedRanges = (segmentRangesByID[id] ?? [:]).reduce(into: [String: PersistedChunkRange]()) { acc, pair in
                acc[String(pair.key)] = PersistedChunkRange(start: pair.value.start, end: pair.value.end)
            }
            let encodedFinished = (finishedSegmentsByID[id] ?? [:]).reduce(into: [String: String]()) { acc, pair in
                acc[String(pair.key)] = pair.value.lastPathComponent
            }
            let completedBytes = completedSegmentBytesByID[id] ?? 0
            return PersistedHTTPDownload(
                id: id,
                sourceURL: item.sourceURL,
                effectiveURL: effectiveURLByID[id] ?? item.sourceURL,
                fileName: item.fileName,
                hasCustomFileName: hasCustomFileNameByID[id] ?? false,
                requestHeaders: requestHeadersByID[id],
                totalBytes: item.totalBytes,
                expectedBytes: expectedBytesByID[id],
                validatorETag: validatorETagByID[id],
                threadCount: item.threadCount,
                isRanged: item.isRanged,
                isPaused: item.phase == .paused,
                segmentCount: segmentCountByID[id] ?? max(1, item.threadCount),
                ranges: encodedRanges,
                finishedSegments: encodedFinished,
                completedSegmentBytes: completedBytes
            )
        }

        do {
            let data = try JSONEncoder().encode(snapshots)
            try data.write(to: persistedStateFileURL, options: [.atomic])
        } catch {
            // Best-effort persistence for background recovery.
        }
    }

    private func restorePersistedState() {
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: persistedStateFileURL),
              let decoded = try? JSONDecoder().decode([PersistedHTTPDownload].self, from: data)
        else {
            return
        }

        var restoredEntries: [HTTPActiveDownload] = []
        for record in decoded {
            let id = record.id
            var ranges: [Int: ChunkRange] = [:]
            for (key, value) in record.ranges {
                if let seg = Int(key), value.end >= value.start {
                    ranges[seg] = ChunkRange(start: value.start, end: value.end)
                }
            }

            var finished: [Int: URL] = [:]
            var recomputedCompletedBytes: Int64 = 0
            for (key, _) in record.finishedSegments {
                guard let seg = Int(key) else { continue }
                let partURL = chunkFileURL(for: id, segment: seg)
                if fm.fileExists(atPath: partURL.path) {
                    finished[seg] = partURL
                    if let range = ranges[seg] {
                        recomputedCompletedBytes += range.length
                    } else if let size = ((try? fm.attributesOfItem(atPath: partURL.path)[.size]) as? NSNumber)?.int64Value {
                        recomputedCompletedBytes += max(0, size)
                    }
                }
            }

            let effectiveCompletedBytes = record.isRanged ? recomputedCompletedBytes : max(0, record.completedSegmentBytes)
            let resolvedTotal = max(0, record.expectedBytes ?? record.totalBytes)

            effectiveURLByID[id] = record.effectiveURL
            hasCustomFileNameByID[id] = record.hasCustomFileName
            if let headers = record.requestHeaders, !headers.isEmpty {
                requestHeadersByID[id] = headers
            }
            if resolvedTotal > 0 {
                expectedBytesByID[id] = resolvedTotal
            }
            if let eTag = record.validatorETag {
                validatorETagByID[id] = eTag
            }
            segmentCountByID[id] = record.segmentCount
            if !ranges.isEmpty {
                segmentRangesByID[id] = ranges
            }
            finishedSegmentsByID[id] = finished
            completedSegmentBytesByID[id] = effectiveCompletedBytes
            taskReceivedBytesByID[id] = [:]
            concurrencyLimitByID[id] = record.threadCount
            segmentRetryCountsByID[id] = [:]
            speedWindowsByID[id] = []

            let entry = HTTPActiveDownload(
                id: id,
                sourceURL: record.sourceURL,
                fileName: record.fileName,
                downloadedBytes: min(resolvedTotal > 0 ? resolvedTotal : effectiveCompletedBytes, effectiveCompletedBytes),
                totalBytes: resolvedTotal,
                speedBytesPerSecond: 0,
                phase: record.isPaused ? .paused : .downloading,
                threadCount: record.threadCount,
                isRanged: record.isRanged
            )
            restoredEntries.append(entry)
        }

        activeDownloads = restoredEntries
    }

    func prepareForTermination() {
        for retryMap in retryTasksByID.values {
            for retryTask in retryMap.values {
                retryTask.cancel()
            }
        }
        retryTasksByID.removeAll()
        persistState()
    }

    func handleBackgroundSessionEvents(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == TeleGrabBackgroundConfig.httpSessionIdentifier else {
            completionHandler()
            return
        }
        backgroundCompletionHandlers[identifier] = completionHandler
        _ = downloadSession
        synchronizeWithBackgroundSession(isInitialRestore: false)
    }

    private func handleDidFinishBackgroundSessionEvents(identifier: String?) {
        let resolvedID = identifier ?? TeleGrabBackgroundConfig.httpSessionIdentifier
        pendingDidFinishBackgroundIdentifiers.insert(resolvedID)
        flushBackgroundCompletionHandlersIfReady()
    }

    private func flushBackgroundCompletionHandlersIfReady() {
        guard assemblingIDs.isEmpty else { return }
        let readyIDs = Array(pendingDidFinishBackgroundIdentifiers)
        for id in readyIDs {
            pendingDidFinishBackgroundIdentifiers.remove(id)
            if let handler = backgroundCompletionHandlers.removeValue(forKey: id) {
                handler()
            }
        }
    }

    func handleDidEnterBackground() {
        persistState()
        if !assemblingIDs.isEmpty {
            BackgroundKeepAliveManager.shared.setActive(true, reason: "http_assembly")
            BackgroundKeepAliveManager.shared.beginExtendedBackgroundTaskIfNeeded()
        }
        if !activeDownloads.isEmpty {
            BackgroundKeepAliveManager.shared.scheduleProcessingTaskIfNeeded()
        }
    }

    func handleBackgroundProcessingTask(_ task: BGProcessingTask) {
        var finished = false
        @MainActor func finish(_ success: Bool) {
            guard !finished else { return }
            finished = true
            task.setTaskCompleted(success: success)
        }

        task.expirationHandler = {
            Task { @MainActor [weak self] in
                self?.persistState()
                finish(false)
            }
        }

        synchronizeWithBackgroundSession(isInitialRestore: false) { [weak self] in
            HLSDownloadManager.shared.synchronizeActiveDownloads()
            self?.persistState()
            finish(true)
        }
    }

    func synchronizeWithBackgroundSession(isInitialRestore: Bool, completion: (() -> Void)? = nil) {
        downloadSession.getAllTasks { [weak self] tasks in
            let snapshot: [(task: URLSessionDownloadTask, taskID: Int, state: URLSessionTask.State, received: Int64, expected: Int64, info: ChunkTaskInfo?)] = tasks.compactMap { task in
                guard let downloadTask = task as? URLSessionDownloadTask else { return nil }
                return (
                    task: downloadTask,
                    taskID: downloadTask.taskIdentifier,
                    state: downloadTask.state,
                    received: downloadTask.countOfBytesReceived,
                    expected: downloadTask.countOfBytesExpectedToReceive,
                    info: Self.parseTaskDescription(downloadTask.taskDescription)
                )
            }

            Task { @MainActor [weak self] in
                guard let self else {
                    completion?()
                    return
                }
                var liveTaskIDsByDownload: [UUID: Set<Int>] = [:]
                var hasRunningByDownload: [UUID: Bool] = [:]
                var hasSuspendedByDownload: [UUID: Bool] = [:]

                for entry in snapshot {
                    guard let info = entry.info,
                          !self.cancelledIDs.contains(info.downloadID),
                          self.activeDownloads.contains(where: { $0.id == info.downloadID })
                    else {
                        continue
                    }

                    self.taskInfoByTaskID[entry.taskID] = info
                    self.tasksByTaskID[entry.taskID] = entry.task
                    liveTaskIDsByDownload[info.downloadID, default: []].insert(entry.taskID)

                    if self.finishedSegmentsByID[info.downloadID]?[info.segment] == nil {
                        self.taskReceivedBytesByID[info.downloadID, default: [:]][entry.taskID] = max(0, entry.received)
                    }

                    let isSingle = (self.segmentCountByID[info.downloadID] ?? 1) == 1
                    if isSingle && entry.expected > 0 && (self.expectedBytesByID[info.downloadID] ?? 0) <= 0 {
                        self.expectedBytesByID[info.downloadID] = entry.expected
                    }

                    if entry.state == .running {
                        hasRunningByDownload[info.downloadID] = true
                    } else if entry.state == .suspended {
                        hasSuspendedByDownload[info.downloadID] = true
                    }
                }

                let activeIDs = self.activeDownloads.map(\.id)
                for id in activeIDs {
                    let liveIDs = liveTaskIDsByDownload[id] ?? []
                    if var byteMap = self.taskReceivedBytesByID[id] {
                        byteMap = byteMap.filter { liveIDs.contains($0.key) }
                        self.taskReceivedBytesByID[id] = byteMap
                    }

                    if let index = self.activeDownloads.firstIndex(where: { $0.id == id }),
                       !self.assemblingIDs.contains(id) {
                        let hasRunning = hasRunningByDownload[id] == true
                        let hasSuspended = hasSuspendedByDownload[id] == true
                        let hasPendingRetries = !(self.retryTasksByID[id]?.isEmpty ?? true)
                        let segmentCount = self.segmentCountByID[id] ?? 1
                        let finishedCount = self.finishedSegmentsByID[id]?.count ?? 0
                        let isReadyToAssemble = self.activeDownloads[index].isRanged && finishedCount == segmentCount

                        if hasRunning {
                            self.activeDownloads[index].phase = .downloading
                        } else if hasSuspended && !hasRunning {
                            self.activeDownloads[index].phase = .paused
                            self.activeDownloads[index].speedBytesPerSecond = 0
                        } else if isInitialRestore && liveIDs.isEmpty && !hasPendingRetries && !isReadyToAssemble {
                            self.activeDownloads[index].phase = .paused
                            self.activeDownloads[index].speedBytesPerSecond = 0
                        }
                    }

                    if let window = self.speedWindowsByID[id],
                       let last = window.last,
                       Foundation.Date().timeIntervalSince(last.date) > 5.0 {
                        self.speedWindowsByID[id] = []
                    }

                    self.updateAggregateProgress(for: id, force: true)
                    self.assembleIfReady(for: id)
                }

                self.persistState()
                self.onDownloadCompleted?()
                completion?()
            }
        }
    }

    private func tempDirectoryURL(for id: UUID) -> URL {
        tempRootDirectoryURL.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func chunkFileURL(for id: UUID, segment: Int) -> URL {
        tempDirectoryURL(for: id).appendingPathComponent("part_\(segment).chunk")
    }

    // MARK: - Public Download API

    func startDownload(
        from url: URL,
        customFileName: String,
        requestHeaders: [String: String] = [:]
    ) async {
        downloadErrorMessage = nil
        isPreparingLink = true
        defer { isPreparingLink = false }

        let reservedHeaders: Set<String> = ["range", "if-range", "accept-encoding", "content-length", "host"]
        let sanitizedHeaders = requestHeaders.filter { key, value in
            !reservedHeaders.contains(key.lowercased()) && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        let probe: HeadProbeResult
        do {
            probe = try await inspectHeaders(for: url, headers: sanitizedHeaders)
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
        if !sanitizedHeaders.isEmpty {
            requestHeadersByID[downloadID] = sanitizedHeaders
        }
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
        persistState()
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
            persistState()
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
            persistState()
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
        persistState()
    }

    // MARK: - HEAD Inspection & Filename Resolution

    private func inspectHeaders(for url: URL, headers: [String: String] = [:]) async throws -> HeadProbeResult {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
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
            for (field, value) in requestHeadersByID[id] ?? [:] {
                request.setValue(value, forHTTPHeaderField: field)
            }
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

        segmentCountByID[id] = 1
        completedSegmentBytesByID[id] = 0
        taskReceivedBytesByID[id] = [:]
        speedWindowsByID[id] = []

        let task: URLSessionDownloadTask
        if let resumeData = resumeDataByID.removeValue(forKey: id) {
            task = downloadSession.downloadTask(withResumeData: resumeData)
        } else {
            var request = URLRequest(url: url)
            for (field, value) in requestHeadersByID[id] ?? [:] {
                request.setValue(value, forHTTPHeaderField: field)
            }
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 60 * 60
            task = downloadSession.downloadTask(with: request)
        }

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
        resumeDataByID.removeValue(forKey: id)

        activeDownloads[index].isRanged = false
        activeDownloads[index].threadCount = 1
        activeDownloads[index].downloadedBytes = 0
        activeDownloads[index].speedBytesPerSecond = 0
        activeDownloads[index].phase = .downloading

        fallbackInProgressIDs.remove(id)
        startSingleStreamDownload(id: id)
        persistState()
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
        fallbackInfo: ChunkTaskInfo?,
        metadata: CompletedResponseMetadata,
        stagingURL: URL
    ) {
        let fm = FileManager.default
        let resolvedInfo = taskInfoByTaskID.removeValue(forKey: taskIdentifier) ?? fallbackInfo
        tasksByTaskID.removeValue(forKey: taskIdentifier)
        guard let info = resolvedInfo else {
            try? fm.removeItem(at: stagingURL)
            return
        }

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
            persistState()
        }

        if isRanged {
            if finishedSegmentsByID[id]?[info.segment] != nil {
                try? fm.removeItem(at: stagingURL)
                taskReceivedBytesByID[id]?[taskIdentifier] = nil
                assembleIfReady(for: id)
                return
            }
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
                persistState()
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
                persistState()
                onDownloadCompleted?()
            } catch {
                try? fm.removeItem(at: stagingURL)
                failDownload(id: id, message: "Downloaded file could not be saved to Documents: \(error.localizedDescription)")
            }
        }
    }

    private func handleTaskError(
        taskIdentifier: Int,
        fallbackInfo: ChunkTaskInfo?,
        domain: String,
        code: Int,
        localizedDescription: String,
        resumeData: Data?
    ) {
        let resolvedInfo = taskInfoByTaskID.removeValue(forKey: taskIdentifier) ?? fallbackInfo
        tasksByTaskID.removeValue(forKey: taskIdentifier)
        guard let info = resolvedInfo else {
            return
        }

        let id = info.downloadID
        guard !cancelledIDs.contains(id),
              !fallbackInProgressIDs.contains(id),
              let itemIndex = activeDownloads.firstIndex(where: { $0.id == id }),
              activeDownloads[itemIndex].phase != .paused
        else {
            return
        }

        let item = activeDownloads[itemIndex]
        taskReceivedBytesByID[id]?[taskIdentifier] = nil

        let transientCodes: Set<Int> = [
            NSURLErrorTimedOut,
            NSURLErrorNetworkConnectionLost,
            NSURLErrorNotConnectedToInternet,
            NSURLErrorCannotConnectToHost,
            NSURLErrorCannotFindHost,
            NSURLErrorDNSLookupFailed,
            NSURLErrorBackgroundSessionWasDisconnected
        ]

        if item.isRanged && domain == NSURLErrorDomain && transientCodes.contains(code) {
            retrySegment(
                downloadID: id,
                segment: info.segment,
                statusCode: 0,
                retryAfterHeader: nil,
                reason: localizedDescription
            )
        } else if !item.isRanged && domain == NSURLErrorDomain && transientCodes.contains(code),
                  let resumeData {
            resumeDataByID[id] = resumeData
            activeDownloads[itemIndex].phase = .paused
            activeDownloads[itemIndex].speedBytesPerSecond = 0
            speedWindowsByID[id] = nil
            persistState()
            downloadErrorMessage = "Download paused (\(localizedDescription)). Tap resume to continue."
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
            // Preserve completed chunks in Application Support so the user can resume later.
            activeDownloads[index].phase = .paused
            activeDownloads[index].speedBytesPerSecond = 0
            speedWindowsByID[id] = nil
            cancelRetryTasks(for: id)
            for task in tasksForDownload(id) where task.state == .running {
                task.suspend()
            }
            persistState()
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

        let bgTaskSlot = BackgroundTaskSlot()
        BackgroundKeepAliveManager.shared.setActive(true, reason: "http_assembly")
        let bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "TeleGrabAssemble") { [weak self] in
            Task { @MainActor [weak self] in
                bgTaskSlot.end()
                self?.flushBackgroundCompletionHandlersIfReady()
            }
        }
        bgTaskSlot.set(bgTaskID)

        let orderedSegments: [(URL, Int64)] = (0..<segmentCount).compactMap { segment in
            guard let partURL = finished[segment], let range = ranges[segment] else { return nil }
            return (partURL, range.length)
        }
        guard orderedSegments.count == segmentCount else {
            reservedDestinationPaths.remove(destinationURL.path)
            assemblingIDs.remove(id)
            bgTaskSlot.end()
            BackgroundKeepAliveManager.shared.setActive(!assemblingIDs.isEmpty, reason: "http_assembly")
            flushBackgroundCompletionHandlersIfReady()
            failDownload(id: id, message: "Missing downloaded chunks required for assembly.")
            return
        }

        let bufferSize = Self.assemblyBufferBytes

        Task { @MainActor [weak self] in
            defer {
                bgTaskSlot.end()
                if let self {
                    BackgroundKeepAliveManager.shared.setActive(!self.assemblingIDs.isEmpty, reason: "http_assembly")
                    self.flushBackgroundCompletionHandlersIfReady()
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
                    self.persistState()
                    return
                }

                self.activeDownloads.removeAll { $0.id == id }
                self.cleanupDownloadState(id: id, deleteTempFiles: true)
                self.persistState()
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
                self.persistState()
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
        persistState()
        downloadErrorMessage = message
    }

    private func clearTrackingMaps(for id: UUID) {
        effectiveURLByID.removeValue(forKey: id)
        hasCustomFileNameByID.removeValue(forKey: id)
        requestHeadersByID.removeValue(forKey: id)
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
        resumeDataByID.removeValue(forKey: id)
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
        let fallbackInfo = Self.parseTaskDescription(downloadTask.taskDescription)
        Task { @MainActor [weak self] in
            guard let self, let info = self.taskInfoByTaskID[taskID] ?? fallbackInfo else { return }
            if self.taskInfoByTaskID[taskID] == nil {
                self.taskInfoByTaskID[taskID] = info
            }
            if self.tasksByTaskID[taskID] == nil {
                self.tasksByTaskID[taskID] = downloadTask
            }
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
        let fallbackInfo = Self.parseTaskDescription(downloadTask.taskDescription)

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
                guard let self else { return }
                let resolvedInfo = self.taskInfoByTaskID.removeValue(forKey: taskID) ?? fallbackInfo
                self.tasksByTaskID.removeValue(forKey: taskID)
                guard let info = resolvedInfo else { return }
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
                fallbackInfo: fallbackInfo,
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
        let fallbackInfo = Self.parseTaskDescription(task.taskDescription)
        let domain = nsError.domain
        let code = nsError.code
        let message = error.localizedDescription
        let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        Task { @MainActor [weak self] in
            self?.handleTaskError(
                taskIdentifier: taskID,
                fallbackInfo: fallbackInfo,
                domain: domain,
                code: code,
                localizedDescription: message,
                resumeData: resumeData
            )
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let identifier = session.configuration.identifier
        Task { @MainActor [weak self] in
            self?.handleDidFinishBackgroundSessionEvents(identifier: identifier)
        }
    }
}

// MARK: - Native HLS (.m3u8) Segment Downloader & Auto-MP4 Engine

enum HLSOutputFormat: String, CaseIterable, Identifiable {
    case mp4 = "mp4"
    case ts = "ts"

    var id: String { rawValue }

    var displayName: String {
        rawValue.uppercased()
    }
}

enum HLSDownloadPhase: Equatable {
    case downloading
    case paused
    case merging
    case converting
}

struct HLSActiveDownload: Identifiable, Equatable {
    let id: UUID
    let sourceURL: URL
    var fileName: String
    var downloadedSegments: Int
    var totalSegments: Int
    var downloadedBytes: Int64
    var speedBytesPerSecond: Double
    var phase: HLSDownloadPhase

    var isPaused: Bool {
        phase == .paused
    }

    var isFinalizing: Bool {
        phase == .merging || phase == .converting
    }

    var progress: Double {
        switch phase {
        case .merging:
            return 0.97
        case .converting:
            return 0.99
        case .downloading, .paused:
            guard totalSegments > 0 else { return 0 }
            return min(0.96, max(0, Double(downloadedSegments) / Double(totalSegments)))
        }
    }

    var percentText: String {
        switch phase {
        case .merging:
            return "97%"
        case .converting:
            return "99%"
        case .downloading, .paused:
            guard totalSegments > 0 else { return "…" }
            let clamped = min(96, max(0, Int((progress * 100).rounded())))
            return "\(clamped)%"
        }
    }

    var detailText: String {
        let sizeText = TeleGrabFormatters.formatBytes(downloadedBytes)
        switch phase {
        case .paused:
            return "Paused • \(downloadedSegments)/\(totalSegments) segs • \(sizeText)"
        case .merging:
            return "Merging \(totalSegments) segs • \(sizeText)"
        case .converting:
            return "Converting to MP4 • \(sizeText)"
        case .downloading:
            return "\(downloadedSegments)/\(totalSegments) segs • \(sizeText) • \(TeleGrabFormatters.formatSpeed(speedBytesPerSecond))"
        }
    }
}

@MainActor
final class HLSDownloadManager: ObservableObject {
    static let shared = HLSDownloadManager()

    static let maxConcurrentWorkers: Int = 12
    static let outputFormatDefaultsKey: String = "hlsOutputFormat"
    private static let maxSegmentRetries: Int = 3
    private static let mergeBufferBytes: Int = 1_048_576

    @Published var activeDownloads: [HLSActiveDownload] = []
    @Published var isPreparingLink: Bool = false
    @Published var downloadErrorMessage: String?

    var onDownloadCompleted: (() -> Void)?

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

    private struct InitSegmentSpec: Sendable {
        let url: URL
        let byteRange: ByteRangeSpec?
    }

    private struct ParsedMediaPlaylist {
        let segments: [SegmentSpec]
        let initSegment: InitSegmentSpec?
    }

    private struct SpeedSample {
        let date: Foundation.Date
        let bytes: Int64
    }

    private struct HLSJobState {
        let id: UUID
        let baseFileName: String
        let tempDir: URL
        let headers: [String: String]
        let segments: [SegmentSpec]
        let keyCache: [URL: Data]
        let hasInitSegment: Bool
        var pendingIndices: [Int]
        var inFlightIndices: Set<Int>
        var completedIndices: Set<Int>
        var inFlightTasks: [Int: Task<Void, Never>]
        var downloadedBytes: Int64
        var speedWindow: [SpeedSample]
        var lastPublishUptime: TimeInterval
    }

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 16
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60 * 60 * 6
        return URLSession(configuration: config)
    }()

    private var jobsByID: [UUID: HLSJobState] = [:]
    private var cancelledIDs: Set<UUID> = []
    private var finalizingIDs: Set<UUID> = []
    private var activeExportSessions: [UUID: AVAssetExportSession] = [:]
    private var reservedDestinationPaths: Set<String> = []

    var documentsDirectoryURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    var tempRootDirectoryURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("TeleGrabHLS", isDirectory: true)
    }

    init() {
        UserDefaults.standard.register(defaults: [Self.outputFormatDefaultsKey: HLSOutputFormat.mp4.rawValue])
        try? FileManager.default.removeItem(at: tempRootDirectoryURL)
    }

    func prepareForTermination() {
        for job in jobsByID.values {
            for task in job.inFlightTasks.values {
                task.cancel()
            }
        }
        for exportSession in activeExportSessions.values {
            exportSession.cancelExport()
        }
        jobsByID.removeAll()
        activeExportSessions.removeAll()
        try? FileManager.default.removeItem(at: tempRootDirectoryURL)
        updateBackgroundKeepAlive()
    }

    private func updateBackgroundKeepAlive() {
        let hasRunning = activeDownloads.contains { !$0.isPaused }
        BackgroundKeepAliveManager.shared.setActive(hasRunning, reason: "hls")
    }

    func handleDidEnterBackground() {
        updateBackgroundKeepAlive()
        if activeDownloads.contains(where: { !$0.isPaused }) {
            BackgroundKeepAliveManager.shared.beginExtendedBackgroundTaskIfNeeded()
            BackgroundKeepAliveManager.shared.scheduleProcessingTaskIfNeeded()
        }
    }

    func synchronizeActiveDownloads() {
        let now = Foundation.Date()
        let activeIDs = activeDownloads.map(\.id)
        for id in activeIDs {
            guard let idx = activeDownloads.firstIndex(where: { $0.id == id }),
                  var job = jobsByID[id]
            else {
                continue
            }
            if let last = job.speedWindow.last, now.timeIntervalSince(last.date) > 5.0 {
                job.speedWindow = []
                activeDownloads[idx].speedBytesPerSecond = 0
            }
            activeDownloads[idx].downloadedSegments = job.completedIndices.count
            activeDownloads[idx].downloadedBytes = job.downloadedBytes
            jobsByID[id] = job
            if activeDownloads[idx].phase == .downloading {
                scheduleNextSegments(for: id)
            }
        }
        updateBackgroundKeepAlive()
    }

    private func tempDirectoryURL(for id: UUID) -> URL {
        tempRootDirectoryURL.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func segmentFileURL(tempDir: URL, index: Int) -> URL {
        tempDir.appendingPathComponent(String(format: "seg_%06d.part", index))
    }

    private func initFileURL(tempDir: URL) -> URL {
        tempDir.appendingPathComponent("init.part")
    }

    // MARK: - Public Download Controls

    func startDownload(
        from url: URL,
        customFileName: String,
        requestHeaders: [String: String] = [:],
        manualKeyURLString: String = ""
    ) async {
        downloadErrorMessage = nil
        isPreparingLink = true
        defer { isPreparingLink = false }

        let reservedHeaders: Set<String> = ["host", "content-length", "range", "if-range"]
        let sanitizedHeaders = requestHeaders.filter { key, value in
            !reservedHeaders.contains(key.lowercased()) && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        let cleanedManualKey = DownloadURLRouter.cleanInput(manualKeyURLString)
        let manualKeyURL: URL?
        if cleanedManualKey.isEmpty {
            manualKeyURL = nil
        } else if let parsedKey = URL(string: cleanedManualKey),
                  let scheme = parsedKey.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = parsedKey.host, !host.isEmpty {
            manualKeyURL = parsedKey
        } else {
            downloadErrorMessage = "Custom AES-128 key URL must be a valid http:// or https:// URL."
            return
        }

        do {
            let playlist = try await resolveMediaPlaylist(
                url: url,
                headers: sanitizedHeaders,
                manualKeyURL: manualKeyURL,
                depth: 0
            )

            guard !playlist.segments.isEmpty else {
                throw makeError("No downloadable segments were found in the HLS playlist.")
            }

            // Fetch and validate all unique AES-128 keys upfront using the same request headers.
            var keyCache: [URL: Data] = [:]
            for segment in playlist.segments {
                guard let keyURL = segment.encryption?.keyURL, keyCache[keyURL] == nil else {
                    continue
                }
                let keyData = try await fetchData(from: keyURL, headers: sanitizedHeaders, byteRange: nil)
                guard keyData.count == kCCKeySizeAES128 else {
                    throw makeError("AES-128 key at \(keyURL.lastPathComponent) must be 16 bytes (received \(keyData.count)).")
                }
                keyCache[keyURL] = keyData
            }

            let downloadID = UUID()
            let baseName = resolveBaseFileName(customInput: customFileName, sourceURL: url, fallbackID: downloadID)
            let tempDir = tempDirectoryURL(for: downloadID)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

            var initialBytes: Int64 = 0
            var hasInitSegment = false
            if let initSpec = playlist.initSegment {
                let initData = try await fetchData(from: initSpec.url, headers: sanitizedHeaders, byteRange: initSpec.byteRange)
                try initData.write(to: initFileURL(tempDir: tempDir), options: .atomic)
                initialBytes = Int64(initData.count)
                hasInitSegment = true
            }

            let entry = HLSActiveDownload(
                id: downloadID,
                sourceURL: url,
                fileName: baseName,
                downloadedSegments: 0,
                totalSegments: playlist.segments.count,
                downloadedBytes: initialBytes,
                speedBytesPerSecond: 0,
                phase: .downloading
            )

            cancelledIDs.remove(downloadID)
            jobsByID[downloadID] = HLSJobState(
                id: downloadID,
                baseFileName: baseName,
                tempDir: tempDir,
                headers: sanitizedHeaders,
                segments: playlist.segments,
                keyCache: keyCache,
                hasInitSegment: hasInitSegment,
                pendingIndices: Array(0..<playlist.segments.count),
                inFlightIndices: [],
                completedIndices: [],
                inFlightTasks: [:],
                downloadedBytes: initialBytes,
                speedWindow: [],
                lastPublishUptime: 0
            )
            activeDownloads.insert(entry, at: 0)
            updateBackgroundKeepAlive()
            scheduleNextSegments(for: downloadID)
        } catch {
            downloadErrorMessage = "HLS error: \(error.localizedDescription)"
        }
    }

    func togglePause(id: UUID) {
        guard let index = activeDownloads.firstIndex(where: { $0.id == id }),
              !finalizingIDs.contains(id),
              var job = jobsByID[id]
        else {
            return
        }

        if activeDownloads[index].phase == .downloading {
            activeDownloads[index].phase = .paused
            activeDownloads[index].speedBytesPerSecond = 0
            job.speedWindow = []

            let inFlight = job.inFlightIndices
            for task in job.inFlightTasks.values {
                task.cancel()
            }
            job.inFlightTasks.removeAll()
            job.inFlightIndices.removeAll()

            // Return canceled in-flight segments to the front of pendingIndices; completed .part files stay in tmp/.
            let requeue = inFlight.subtracting(job.completedIndices).sorted()
            if !requeue.isEmpty {
                job.pendingIndices = requeue + job.pendingIndices.filter { !inFlight.contains($0) }
            }
            jobsByID[id] = job
            updateBackgroundKeepAlive()
        } else if activeDownloads[index].phase == .paused {
            activeDownloads[index].phase = .downloading
            job.speedWindow = []
            jobsByID[id] = job
            updateBackgroundKeepAlive()
            scheduleNextSegments(for: id)
            if job.completedIndices.count == job.segments.count {
                finalizeDownload(for: id)
            }
        }
    }

    func cancelDownload(id: UUID) {
        cancelledIDs.insert(id)
        if let job = jobsByID[id] {
            for task in job.inFlightTasks.values {
                task.cancel()
            }
        }
        if let exportSession = activeExportSessions.removeValue(forKey: id) {
            exportSession.cancelExport()
        }
        let tempDir = jobsByID[id]?.tempDir ?? tempDirectoryURL(for: id)
        activeDownloads.removeAll { $0.id == id }
        jobsByID.removeValue(forKey: id)
        if !finalizingIDs.contains(id) {
            try? FileManager.default.removeItem(at: tempDir)
            cancelledIDs.remove(id)
        }
        updateBackgroundKeepAlive()
    }

    // MARK: - Playlist Fetching & Parsing

    private func resolveMediaPlaylist(
        url: URL,
        headers: [String: String],
        manualKeyURL: URL?,
        depth: Int
    ) async throws -> ParsedMediaPlaylist {
        guard depth <= 3 else {
            throw makeError("Too many nested HLS master playlists.")
        }

        let (data, response) = try await performRequest(url: url, headers: headers, byteRange: nil)
        let effectiveURL = response.url ?? url
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        let hasStreamInf = lines.contains { $0.hasPrefix("#EXT-X-STREAM-INF") }
        if !text.contains("#EXTM3U") && !hasStreamInf && !text.contains("#EXTINF") {
            throw makeError("URL did not return a valid M3U8 playlist.")
        }

        if hasStreamInf {
            var bestVariant: (bandwidth: Int64, url: URL)?
            var pendingBandwidth: Int64?

            for line in lines where !line.isEmpty {
                if line.hasPrefix("#EXT-X-STREAM-INF:") {
                    let attrs = parseAttributeList(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
                    let bw = attrs["BANDWIDTH"].flatMap { Int64($0) }
                        ?? attrs["AVERAGE-BANDWIDTH"].flatMap { Int64($0) }
                        ?? 0
                    pendingBandwidth = bw
                } else if line.hasPrefix("#") {
                    continue
                } else if let bw = pendingBandwidth {
                    pendingBandwidth = nil
                    if let variantURL = URL(string: line, relativeTo: effectiveURL)?.absoluteURL {
                        if bestVariant == nil || bw > bestVariant!.bandwidth {
                            bestVariant = (bw, variantURL)
                        }
                    }
                }
            }

            guard let chosen = bestVariant else {
                throw makeError("Master playlist contains no playable variant URLs.")
            }

            return try await resolveMediaPlaylist(
                url: chosen.url,
                headers: headers,
                manualKeyURL: manualKeyURL,
                depth: depth + 1
            )
        }

        var mediaSequence: UInt64 = 0
        var activeEncryption: EncryptionSpec?
        var initSegment: InitSegmentSpec?
        var pendingByteRange: ByteRangeSpec?
        var lastByteRangeEnd: Int64 = 0
        var segments: [SegmentSpec] = []

        if let manualKeyURL {
            activeEncryption = EncryptionSpec(keyURL: manualKeyURL, explicitIV: nil)
        }

        for line in lines where !line.isEmpty {
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                let rawSeq = line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                mediaSequence = UInt64(rawSeq) ?? 0
            } else if line.hasPrefix("#EXT-X-KEY:") {
                let attrs = parseAttributeList(String(line.dropFirst("#EXT-X-KEY:".count)))
                let method = (attrs["METHOD"] ?? "").uppercased()
                if method == "NONE" {
                    activeEncryption = manualKeyURL.map { EncryptionSpec(keyURL: $0, explicitIV: nil) }
                } else if method == "AES-128" {
                    let iv = attrs["IV"].flatMap { parseHexIV($0) }
                    if let manualKeyURL {
                        activeEncryption = EncryptionSpec(keyURL: manualKeyURL, explicitIV: iv)
                    } else if let rawKeyURI = attrs["URI"],
                              let keyURL = URL(string: rawKeyURI, relativeTo: effectiveURL)?.absoluteURL {
                        activeEncryption = EncryptionSpec(keyURL: keyURL, explicitIV: iv)
                    } else {
                        throw makeError("Playlist specifies AES-128 encryption without a valid key URI.")
                    }
                } else if !method.isEmpty {
                    throw makeError("This HLS stream uses DRM encryption (\(method)), which cannot be decrypted natively.")
                }
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let attrs = parseAttributeList(String(line.dropFirst("#EXT-X-MAP:".count)))
                if let rawURI = attrs["URI"],
                   let mapURL = URL(string: rawURI, relativeTo: effectiveURL)?.absoluteURL {
                    let mapRange = attrs["BYTERANGE"].flatMap { parseByteRange($0, fallbackOffset: 0) }
                    initSegment = InitSegmentSpec(url: mapURL, byteRange: mapRange)
                }
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                let spec = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
                if let parsedRange = parseByteRange(spec, fallbackOffset: lastByteRangeEnd) {
                    pendingByteRange = parsedRange
                    lastByteRangeEnd = parsedRange.offset + parsedRange.length
                }
            } else if line.hasPrefix("#") {
                continue
            } else {
                guard let segURL = URL(string: line, relativeTo: effectiveURL)?.absoluteURL else {
                    continue
                }
                let index = segments.count
                let seqNum = mediaSequence + UInt64(index)
                segments.append(
                    SegmentSpec(
                        index: index,
                        sequenceNumber: seqNum,
                        url: segURL,
                        byteRange: pendingByteRange,
                        encryption: activeEncryption
                    )
                )
                pendingByteRange = nil
            }
        }

        return ParsedMediaPlaylist(segments: segments, initSegment: initSegment)
    }

    private func parseAttributeList(_ raw: String) -> [String: String] {
        var result: [String: String] = [:]
        var index = raw.startIndex

        while index < raw.endIndex {
            while index < raw.endIndex && (raw[index] == "," || raw[index] == " ") {
                index = raw.index(after: index)
            }
            let keyStart = index
            while index < raw.endIndex && raw[index] != "=" && raw[index] != "," {
                index = raw.index(after: index)
            }
            let key = String(raw[keyStart..<index]).trimmingCharacters(in: .whitespaces).uppercased()
            guard index < raw.endIndex, raw[index] == "=" else {
                continue
            }
            index = raw.index(after: index)

            let value: String
            if index < raw.endIndex && raw[index] == "\"" {
                index = raw.index(after: index)
                let valStart = index
                while index < raw.endIndex && raw[index] != "\"" {
                    index = raw.index(after: index)
                }
                value = String(raw[valStart..<index])
                if index < raw.endIndex {
                    index = raw.index(after: index)
                }
            } else {
                let valStart = index
                while index < raw.endIndex && raw[index] != "," {
                    index = raw.index(after: index)
                }
                value = String(raw[valStart..<index]).trimmingCharacters(in: .whitespaces)
            }

            if !key.isEmpty {
                result[key] = value
            }
        }
        return result
    }

    private func parseByteRange(_ raw: String, fallbackOffset: Int64) -> ByteRangeSpec? {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "@")
        guard let lenStr = parts.first, let length = Int64(lenStr), length > 0 else {
            return nil
        }
        let offset: Int64
        if parts.count >= 2, let parsedOffset = Int64(parts[1]), parsedOffset >= 0 {
            offset = parsedOffset
        } else {
            offset = fallbackOffset
        }
        return ByteRangeSpec(offset: offset, length: length)
    }

    private func parseHexIV(_ raw: String) -> Data? {
        var hex = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.lowercased().hasPrefix("0x") {
            hex.removeFirst(2)
        }
        guard !hex.isEmpty, hex.count <= 32 else { return nil }
        if hex.count < 32 {
            hex = String(repeating: "0", count: 32 - hex.count) + hex
        }
        var data = Data(capacity: 16)
        var i = hex.startIndex
        while i < hex.endIndex {
            let next = hex.index(i, offsetBy: 2)
            guard let byte = UInt8(hex[i..<next], radix: 16) else { return nil }
            data.append(byte)
            i = next
        }
        return data.count == 16 ? data : nil
    }

    // MARK: - Concurrent Segment Workers & AES-128 Decryption

    private func scheduleNextSegments(for id: UUID) {
        guard !cancelledIDs.contains(id),
              !finalizingIDs.contains(id),
              let itemIndex = activeDownloads.firstIndex(where: { $0.id == id }),
              activeDownloads[itemIndex].phase == .downloading,
              var job = jobsByID[id]
        else {
            return
        }

        while job.inFlightIndices.count < Self.maxConcurrentWorkers, !job.pendingIndices.isEmpty {
            let segIndex = job.pendingIndices.removeFirst()
            guard !job.completedIndices.contains(segIndex),
                  !job.inFlightIndices.contains(segIndex)
            else {
                continue
            }

            let segment = job.segments[segIndex]
            let partURL = segmentFileURL(tempDir: job.tempDir, index: segIndex)
            let headers = job.headers
            let keyData = segment.encryption.flatMap { job.keyCache[$0.keyURL] }
            let urlSession = session

            job.inFlightIndices.insert(segIndex)
            let task = Task { [weak self] in
                do {
                    var bytes = try await Self.downloadSegmentWithRetry(
                        session: urlSession,
                        segment: segment,
                        headers: headers,
                        maxRetries: Self.maxSegmentRetries
                    )
                    if Task.isCancelled { return }

                    if let enc = segment.encryption {
                        guard let keyData else {
                            throw NSError(
                                domain: "HLSDownloadManager",
                                code: -2,
                                userInfo: [NSLocalizedDescriptionKey: "Missing AES-128 key for segment \(segIndex + 1)."]
                            )
                        }
                        let iv = enc.explicitIV ?? Self.makeSequenceIV(segment.sequenceNumber)
                        bytes = try Self.decryptAES128CBC(data: bytes, key: keyData, iv: iv)
                    }

                    if Task.isCancelled { return }
                    try bytes.write(to: partURL, options: .atomic)
                    let writtenSize = Int64(bytes.count)

                    await MainActor.run { [weak self] in
                        self?.handleSegmentSucceeded(id: id, segmentIndex: segIndex, bytesWritten: writtenSize)
                    }
                } catch {
                    if Task.isCancelled { return }
                    let reason = error.localizedDescription
                    await MainActor.run { [weak self] in
                        self?.handleSegmentFailed(id: id, segmentIndex: segIndex, reason: reason)
                    }
                }
            }
            job.inFlightTasks[segIndex] = task
        }

        jobsByID[id] = job
    }

    private func handleSegmentSucceeded(id: UUID, segmentIndex: Int, bytesWritten: Int64) {
        guard !cancelledIDs.contains(id),
              var job = jobsByID[id],
              let activeIndex = activeDownloads.firstIndex(where: { $0.id == id })
        else {
            return
        }

        job.inFlightTasks.removeValue(forKey: segmentIndex)
        job.inFlightIndices.remove(segmentIndex)
        if job.completedIndices.insert(segmentIndex).inserted {
            job.downloadedBytes += max(0, bytesWritten)
        }

        let isComplete = job.completedIndices.count == job.segments.count
        let now = Foundation.Date()
        var window = job.speedWindow
        if let last = window.last, job.downloadedBytes < last.bytes || now.timeIntervalSince(last.date) > 5.0 {
            window = []
        }
        window.append(SpeedSample(date: now, bytes: job.downloadedBytes))
        window = window.filter { now.timeIntervalSince($0.date) <= 3.0 }
        job.speedWindow = window

        let nowUptime = ProcessInfo.processInfo.systemUptime
        let shouldPublish = isComplete || (nowUptime - job.lastPublishUptime >= 0.2)
        if shouldPublish {
            job.lastPublishUptime = nowUptime
            var updated = activeDownloads[activeIndex]
            updated.downloadedSegments = job.completedIndices.count
            updated.downloadedBytes = job.downloadedBytes
            if updated.phase == .downloading, let first = window.first {
                let elapsed = now.timeIntervalSince(first.date)
                if elapsed >= 0.25 {
                    updated.speedBytesPerSecond = Double(max(0, job.downloadedBytes - first.bytes)) / elapsed
                }
            }
            activeDownloads[activeIndex] = updated
        }

        jobsByID[id] = job

        if isComplete {
            finalizeDownload(for: id)
        } else {
            scheduleNextSegments(for: id)
        }
    }

    private func handleSegmentFailed(id: UUID, segmentIndex: Int, reason: String) {
        guard !cancelledIDs.contains(id),
              var job = jobsByID[id],
              let activeIndex = activeDownloads.firstIndex(where: { $0.id == id }),
              activeDownloads[activeIndex].phase == .downloading
        else {
            return
        }

        // Pause cleanly and keep completed .part files so the user can resume when connectivity returns.
        let inFlight = job.inFlightIndices
        for task in job.inFlightTasks.values {
            task.cancel()
        }
        job.inFlightTasks.removeAll()
        job.inFlightIndices.removeAll()

        let requeue = inFlight.subtracting(job.completedIndices).sorted()
        if !requeue.isEmpty {
            job.pendingIndices = requeue + job.pendingIndices.filter { !inFlight.contains($0) }
        }
        job.speedWindow = []
        jobsByID[id] = job

        activeDownloads[activeIndex].phase = .paused
        activeDownloads[activeIndex].speedBytesPerSecond = 0
        updateBackgroundKeepAlive()
        downloadErrorMessage = "HLS segment \(segmentIndex + 1) failed (\(reason)). Paused — tap resume to retry."
    }

    // MARK: - Merge & Auto-Export to Real MP4 (with TS Fallback)

    private func finalizeDownload(for id: UUID) {
        guard !cancelledIDs.contains(id),
              finalizingIDs.insert(id).inserted,
              let job = jobsByID[id],
              let activeIndex = activeDownloads.firstIndex(where: { $0.id == id })
        else {
            return
        }

        activeDownloads[activeIndex].phase = .merging
        activeDownloads[activeIndex].speedBytesPerSecond = 0

        let preferredRaw = UserDefaults.standard.string(forKey: Self.outputFormatDefaultsKey) ?? HLSOutputFormat.mp4.rawValue
        let preferredFormat = HLSOutputFormat(rawValue: preferredRaw) ?? .mp4

        let tempDir = job.tempDir
        let segmentCount = job.segments.count
        let hasInitSegment = job.hasInitSegment
        let mergedExt = hasInitSegment ? "mp4" : "ts"
        let mergedURL = tempDir.appendingPathComponent("merged.\(mergedExt)")
        let remuxedURL = tempDir.appendingPathComponent("remuxed.mp4")
        let baseFileName = job.baseFileName
        let bufferSize = Self.mergeBufferBytes
        let initPartURL = initFileURL(tempDir: tempDir)
        let orderedPartURLs = (0..<segmentCount).map { segmentFileURL(tempDir: tempDir, index: $0) }

        var bgTaskID: UIBackgroundTaskIdentifier = .invalid
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "TeleGrabHLSFinalize") {
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
                bgTaskID = .invalid
            }
        }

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
                    try? fm.removeItem(at: mergedURL)
                    guard fm.createFile(atPath: mergedURL.path, contents: nil) else {
                        throw CocoaError(.fileWriteUnknown)
                    }

                    let outputHandle = try FileHandle(forWritingTo: mergedURL)
                    var outputClosed = false
                    defer {
                        if !outputClosed {
                            try? outputHandle.close()
                        }
                    }

                    func appendPart(at partURL: URL) throws {
                        guard fm.fileExists(atPath: partURL.path) else {
                            throw CocoaError(.fileReadNoSuchFile)
                        }
                        let inputHandle = try FileHandle(forReadingFrom: partURL)
                        defer { try? inputHandle.close() }
                        while true {
                            let shouldBreak: Bool = try autoreleasepool {
                                let data = try inputHandle.read(upToCount: bufferSize) ?? Data()
                                if data.isEmpty { return true }
                                try outputHandle.write(contentsOf: data)
                                return false
                            }
                            if shouldBreak { break }
                        }
                        try outputHandle.synchronize()
                        try? fm.removeItem(at: partURL)
                    }

                    if hasInitSegment && fm.fileExists(atPath: initPartURL.path) {
                        try appendPart(at: initPartURL)
                    }
                    for partURL in orderedPartURLs {
                        try appendPart(at: partURL)
                    }

                    try outputHandle.synchronize()
                    try outputHandle.close()
                    outputClosed = true
                }.value

                guard let self else { return }
                if self.cancelledIDs.contains(id) {
                    self.cleanupFinalization(id: id, tempDir: tempDir)
                    return
                }

                var finalTempURL = mergedURL
                var finalExt = mergedExt

                // Remux TS to a real MP4 container using passthrough when requested and supported.
                if preferredFormat == .mp4 && !hasInitSegment {
                    if let idx = self.activeDownloads.firstIndex(where: { $0.id == id }) {
                        self.activeDownloads[idx].phase = .converting
                    }

                    let asset = AVURLAsset(url: mergedURL)
                    if let exportSession = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough),
                       exportSession.supportedFileTypes.contains(.mp4) {
                        try? FileManager.default.removeItem(at: remuxedURL)
                        exportSession.outputURL = remuxedURL
                        exportSession.outputFileType = .mp4
                        exportSession.shouldOptimizeForNetworkUse = true
                        self.activeExportSessions[id] = exportSession

                        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                            exportSession.exportAsynchronously {
                                continuation.resume()
                            }
                        }

                        self.activeExportSessions.removeValue(forKey: id)
                        if self.cancelledIDs.contains(id) {
                            self.cleanupFinalization(id: id, tempDir: tempDir)
                            return
                        }

                        let remuxSize = ((try? FileManager.default.attributesOfItem(atPath: remuxedURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
                        if exportSession.status == .completed && remuxSize > 0 {
                            finalTempURL = remuxedURL
                            finalExt = "mp4"
                        } else {
                            // Graceful fallback: keep valid merged .ts file rather than blindly renaming.
                            try? FileManager.default.removeItem(at: remuxedURL)
                            finalTempURL = mergedURL
                            finalExt = "ts"
                        }
                    }
                }

                let targetFileName = "\(baseFileName).\(finalExt)"
                let destinationURL = self.uniqueDestinationURL(for: targetFileName)
                self.reservedDestinationPaths.insert(destinationURL.path)
                defer { self.reservedDestinationPaths.remove(destinationURL.path) }

                try FileManager.default.moveItem(at: finalTempURL, to: destinationURL)
                try? FileManager.default.setAttributes(
                    [.modificationDate: Foundation.Date()],
                    ofItemAtPath: destinationURL.path
                )

                self.cleanupFinalization(id: id, tempDir: tempDir)
                self.onDownloadCompleted?()
            } catch {
                guard let self else { return }
                let wasCancelled = self.cancelledIDs.contains(id)
                self.cleanupFinalization(id: id, tempDir: tempDir)
                if !wasCancelled {
                    self.downloadErrorMessage = "Failed to finalize HLS download: \(error.localizedDescription)"
                }
            }
        }
    }

    private func cleanupFinalization(id: UUID, tempDir: URL) {
        activeExportSessions.removeValue(forKey: id)
        finalizingIDs.remove(id)
        cancelledIDs.remove(id)
        jobsByID.removeValue(forKey: id)
        activeDownloads.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: tempDir)
        updateBackgroundKeepAlive()
    }

    // MARK: - Networking & Crypto Helpers

    private func performRequest(
        url: URL,
        headers: [String: String],
        byteRange: ByteRangeSpec?
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        if let byteRange {
            request.setValue(byteRange.headerValue, forHTTPHeaderField: "Range")
        }
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw makeError("Unexpected non-HTTP response for \(url.lastPathComponent).")
        }
        guard (200...299).contains(http.statusCode) else {
            throw makeError("Server returned HTTP \(http.statusCode) for \(url.lastPathComponent).")
        }
        return (data, http)
    }

    private func fetchData(
        from url: URL,
        headers: [String: String],
        byteRange: ByteRangeSpec?
    ) async throws -> Data {
        let (data, _) = try await performRequest(url: url, headers: headers, byteRange: byteRange)
        return data
    }

    private nonisolated static func downloadSegmentWithRetry(
        session: URLSession,
        segment: SegmentSpec,
        headers: [String: String],
        maxRetries: Int
    ) async throws -> Data {
        var lastError: Swift.Error?
        for attempt in 0...maxRetries {
            if Task.isCancelled { throw CancellationError() }
            do {
                var request = URLRequest(url: segment.url)
                for (field, value) in headers {
                    request.setValue(value, forHTTPHeaderField: field)
                }
                if let byteRange = segment.byteRange {
                    request.setValue(byteRange.headerValue, forHTTPHeaderField: "Range")
                }
                request.cachePolicy = .reloadIgnoringLocalCacheData
                let (data, response) = try await session.data(for: request)
                if let http = response as? HTTPURLResponse {
                    guard (200...299).contains(http.statusCode) else {
                        let statusErr = NSError(
                            domain: "HLSDownloadManager",
                            code: http.statusCode,
                            userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
                        )
                        if (500...599).contains(http.statusCode) || http.statusCode == 429 {
                            lastError = statusErr
                            if attempt < maxRetries {
                                let delay = UInt64(pow(2.0, Double(attempt))) * 1_000_000_000
                                try? await Task.sleep(nanoseconds: delay)
                                continue
                            }
                        }
                        throw statusErr
                    }
                }
                return data
            } catch {
                if Task.isCancelled || error is CancellationError {
                    throw CancellationError()
                }
                lastError = error
                if attempt < maxRetries {
                    let delay = UInt64(pow(2.0, Double(attempt))) * 1_000_000_000
                    try? await Task.sleep(nanoseconds: delay)
                    continue
                }
            }
        }
        throw lastError ?? NSError(
            domain: "HLSDownloadManager",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "Segment download failed."]
        )
    }

    private nonisolated static func makeSequenceIV(_ sequence: UInt64) -> Data {
        var iv = Data(count: 16)
        var bigEndian = sequence.bigEndian
        withUnsafeBytes(of: &bigEndian) { bytes in
            iv.replaceSubrange(8..<16, with: bytes)
        }
        return iv
    }

    private nonisolated static func decryptAES128CBC(
        data: Data,
        key: Data,
        iv: Data
    ) throws -> Data {
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128 else {
            throw NSError(
                domain: "HLSDownloadManager",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid AES-128 key or IV length."]
            )
        }
        let outCapacity = data.count + kCCBlockSizeAES128
        var outBuffer = Data(count: outCapacity)
        var numBytesDecrypted: size_t = 0

        let status: CCCryptorStatus = outBuffer.withUnsafeMutableBytes { outBytes in
            data.withUnsafeBytes { dataBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress,
                            key.count,
                            ivBytes.baseAddress,
                            dataBytes.baseAddress,
                            data.count,
                            outBytes.baseAddress,
                            outCapacity,
                            &numBytesDecrypted
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess else {
            throw NSError(
                domain: "HLSDownloadManager",
                code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "AES-128 decryption failed (code \(status))."]
            )
        }
        outBuffer.removeSubrange(numBytesDecrypted..<outBuffer.count)
        return outBuffer
    }

    private func resolveBaseFileName(customInput: String, sourceURL: URL, fallbackID: UUID) -> String {
        let stripKnownExt: (String) -> String = { raw in
            let sanitized = TeleGrabFormatters.sanitizeFileName(raw)
            let ext = (sanitized as NSString).pathExtension.lowercased()
            if ["m3u8", "ts", "mp4", "m4s"].contains(ext) {
                return TeleGrabFormatters.sanitizeFileName((sanitized as NSString).deletingPathExtension)
            }
            return sanitized
        }

        let customClean = stripKnownExt(customInput)
        if !customClean.isEmpty {
            return customClean
        }

        let rawLeaf = sourceURL.lastPathComponent.removingPercentEncoding ?? sourceURL.lastPathComponent
        let urlClean = stripKnownExt(rawLeaf).lowercased()
        let genericNames: Set<String> = ["", "index", "master", "playlist", "stream", "video", "manifest", "chunklist"]
        if !genericNames.contains(urlClean) {
            return stripKnownExt(rawLeaf)
        }

        let hostStem = (sourceURL.host ?? "hls")
            .replacingOccurrences(of: "www.", with: "")
            .split(separator: ".")
            .first
            .map(String.init) ?? "hls"
        let cleanHost = TeleGrabFormatters.sanitizeFileName(hostStem)
        let prefix = cleanHost.isEmpty ? "hls" : cleanHost
        return "\(prefix)_video_\(fallbackID.uuidString.prefix(6))"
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

    private func makeError(_ message: String) -> NSError {
        NSError(
            domain: "HLSDownloadManager",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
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

// MARK: - Root Container & Custom 3-Tab Navigation

enum TeleGrabTab: Hashable {
    case downloader
    case web
    case settings
}

struct ContentView: View {
    @EnvironmentObject private var manager: TeleGrabManager
    @EnvironmentObject private var httpManager: MultiThreadDownloadManager
    @EnvironmentObject private var hlsManager: HLSDownloadManager
    @EnvironmentObject private var webController: WebBrowserController
    @EnvironmentObject private var remoteService: RemoteServerService

    @State private var selectedTab: TeleGrabTab = .downloader
    @State private var hasVisitedWebTab: Bool = false
    @State private var playingItem: CompletedDownload?
    @State private var sharingItem: CompletedDownload?
    @State private var showColabQueue: Bool = false

    var body: some View {
        ZStack {
            TeleGrabTheme.background
                .ignoresSafeArea()

            ZStack {
                if hasVisitedWebTab {
                    WebBrowserTabView(selectedTab: $selectedTab, showColabQueue: $showColabQueue)
                        .opacity(selectedTab == .web ? 1 : 0)
                        .allowsHitTesting(selectedTab == .web)
                        .accessibilityHidden(selectedTab != .web)
                }

                if selectedTab == .downloader {
                    DownloaderTabView(
                        selectedTab: $selectedTab,
                        playingItem: $playingItem,
                        sharingItem: $sharingItem,
                        showColabQueue: $showColabQueue
                    )
                } else if selectedTab == .settings {
                    SettingsTabView(showColabQueue: $showColabQueue)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            httpManager.onDownloadCompleted = {
                manager.refreshCompletedFiles()
            }
            hlsManager.onDownloadCompleted = {
                manager.refreshCompletedFiles()
            }
        }
        .onChange(of: selectedTab) { newTab in
            if newTab == .web {
                hasVisitedWebTab = true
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
        .sheet(isPresented: $showColabQueue) {
            ColabQueueSheet()
                .environmentObject(remoteService)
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
                    tab: .web,
                    title: "Web",
                    activeSymbol: "globe",
                    inactiveSymbol: "globe"
                )
                tabButton(
                    tab: .settings,
                    title: "Settings",
                    activeSymbol: "gearshape.fill",
                    inactiveSymbol: "gearshape"
                )
            }
            .padding(.horizontal, TeleGrabTheme.spaceMD)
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
            if selectedTab != tab {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                selectedTab = tab
            }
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
    @EnvironmentObject private var hlsManager: HLSDownloadManager
    @EnvironmentObject private var draftStore: DownloaderDraftStore
    @EnvironmentObject private var webController: WebBrowserController
    @EnvironmentObject private var remoteService: RemoteServerService

    @Binding var selectedTab: TeleGrabTab
    @Binding var playingItem: CompletedDownload?
    @Binding var sharingItem: CompletedDownload?
    @Binding var showColabQueue: Bool

    @FocusState private var focusedField: Field?
    @State private var isSendingToColab: Bool = false
    @State private var colabAlertTitle: String = ""
    @State private var colabAlertMessage: String?
    @State private var colabAlertShowsSettingsAction: Bool = false
    @State private var colabSuccessMessage: String?

    private enum Field: Hashable {
        case url
        case customFilename
        case aesKeyURL
    }

    private var currentRoute: DownloadLinkRoute {
        DownloadURLRouter.classify(draftStore.urlText)
    }

    private var isSubmitting: Bool {
        manager.isResolvingLink || httpManager.isPreparingLink || hlsManager.isPreparingLink
    }

    private var ctaButtonTitle: String {
        if manager.isResolvingLink {
            return "Fetching from Telegram..."
        }
        if httpManager.isPreparingLink {
            return "Inspecting URL..."
        }
        if hlsManager.isPreparingLink {
            return "Parsing HLS playlist..."
        }
        switch currentRoute {
        case .telegram:
            return "Download from Telegram"
        case .hls:
            return "Download HLS Stream"
        case .http:
            return "Download File"
        case .invalid:
            return "Download"
        }
    }

    private var activeDownloadCount: Int {
        manager.activeDownloads.count + httpManager.activeDownloads.count + hlsManager.activeDownloads.count
    }

    private var activeErrorMessage: String? {
        manager.downloadErrorMessage ?? httpManager.downloadErrorMessage ?? hlsManager.downloadErrorMessage
    }

    private var matchedCapturedMetadata: CapturedColabMetadata? {
        guard let targetURL = resolveColabTargetURL(draftStore.urlText) else { return nil }
        return resolveCapturedMetadata(for: targetURL)
    }

    var body: some View {
        VStack(spacing: 0) {
            topHeader
                .contentShape(Rectangle())
                .onTapGesture {
                    if focusedField != nil {
                        dismissKeyboard()
                    }
                }

            GeometryReader { proxy in
                ScrollView {
                    ZStack(alignment: .top) {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture {
                                dismissKeyboard()
                            }

                        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSection) {
                            inputCard
                            activeSection
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if focusedField != nil {
                                        dismissKeyboard()
                                    }
                                }
                            completedSection
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if focusedField != nil {
                                        dismissKeyboard()
                                    }
                                }
                        }
                        .padding(.horizontal, TeleGrabTheme.spaceLG)
                        .padding(.top, TeleGrabTheme.spaceSM)
                        .padding(.bottom, TeleGrabTheme.spaceXL)
                    }
                    .frame(minHeight: proxy.size.height, alignment: .top)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .background(TeleGrabTheme.background)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Button {
                    pasteIntoFocusedField()
                } label: {
                    SwiftUI.Text("Paste")
                        .font(.system(size: 15, weight: .medium))
                }

                Spacer()

                Button {
                    dismissKeyboard()
                } label: {
                    SwiftUI.Text("Done")
                        .font(.system(size: 15, weight: .semibold))
                }
            }
        }
        .onAppear {
            manager.refreshCompletedFiles()
        }
        .alert(
            colabAlertTitle.isEmpty ? "Colab Server" : colabAlertTitle,
            isPresented: Binding(
                get: { colabAlertMessage != nil },
                set: { isPresented in
                    if !isPresented {
                        colabAlertMessage = nil
                    }
                }
            )
        ) {
            if colabAlertShowsSettingsAction {
                Button("Open Settings") {
                    colabAlertMessage = nil
                    dismissKeyboard()
                    selectedTab = .settings
                }
                Button("Cancel", role: .cancel) {
                    colabAlertMessage = nil
                }
            } else {
                Button("OK", role: .cancel) {
                    colabAlertMessage = nil
                }
            }
        } message: {
            SwiftUI.Text(colabAlertMessage ?? "")
        }
    }

    private var topHeader: some View {
        HStack(alignment: .center, spacing: TeleGrabTheme.spaceSM) {
            SwiftUI.Text("TeleGrab")
                .font(.system(size: 30, weight: .bold))
                .tracking(-0.4)
                .foregroundColor(TeleGrabTheme.textPrimary)

            Spacer(minLength: TeleGrabTheme.spaceSM)

            Button {
                dismissKeyboard()
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showColabQueue = true
            } label: {
                Image(systemName: "server.rack")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(remoteService.hasConfiguredServer ? TeleGrabTheme.accentBlue : TeleGrabTheme.textSecondary)
                    .frame(width: 36, height: 36)
                    .background(
                        Circle()
                            .fill(remoteService.hasConfiguredServer ? TeleGrabTheme.accentBlueTint : TeleGrabTheme.surfaceCard)
                            .overlay(
                                Circle()
                                    .stroke(
                                        remoteService.hasConfiguredServer ? TeleGrabTheme.accentBlue.opacity(0.45) : TeleGrabTheme.borderSubtle,
                                        lineWidth: 1
                                    )
                            )
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open Colab Queue")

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
                dismissKeyboard()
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
            // URL field with inline clear and embedded Paste button
            HStack(spacing: TeleGrabTheme.spaceSM) {
                TextField(
                    "",
                    text: $draftStore.urlText,
                    prompt: SwiftUI.Text("Paste t.me/..., https://..., or .m3u8 link")
                        .foregroundColor(TeleGrabTheme.textTertiary)
                )
                .font(.system(size: 15, weight: .regular))
                .foregroundColor(TeleGrabTheme.textPrimary)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($focusedField, equals: .url)
                .onSubmit {
                    dismissKeyboard()
                }

                if !draftStore.urlText.isEmpty {
                    Button {
                        draftStore.urlText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundColor(TeleGrabTheme.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear URL")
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
            HStack(spacing: TeleGrabTheme.spaceSM) {
                TextField(
                    "",
                    text: $draftStore.customFilename,
                    prompt: SwiftUI.Text("Custom filename (optional)")
                        .foregroundColor(TeleGrabTheme.textTertiary)
                )
                .font(.system(size: 15, weight: .regular))
                .foregroundColor(TeleGrabTheme.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($focusedField, equals: .customFilename)
                .onSubmit {
                    dismissKeyboard()
                }

                if !draftStore.customFilename.isEmpty {
                    Button {
                        draftStore.customFilename = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundColor(TeleGrabTheme.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear custom filename")
                }
            }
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

            // Optional manual AES-128 key URL override for HLS streams
            if case .hls = currentRoute {
                HStack(spacing: TeleGrabTheme.spaceSM) {
                    TextField(
                        "",
                        text: $draftStore.customAESKeyURL,
                        prompt: SwiftUI.Text("Custom AES-128 key URL (optional)")
                            .foregroundColor(TeleGrabTheme.textTertiary)
                    )
                    .font(.system(size: 14, weight: .regular))
                    .foregroundColor(TeleGrabTheme.textPrimary)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .focused($focusedField, equals: .aesKeyURL)
                    .onSubmit {
                        dismissKeyboard()
                    }

                    if !draftStore.customAESKeyURL.isEmpty {
                        Button {
                            draftStore.customAESKeyURL = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundColor(TeleGrabTheme.textTertiary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear AES key URL")
                    }
                }
                .frame(minHeight: 44)
                .padding(.horizontal, TeleGrabTheme.spaceMD)
                .background(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                        .fill(TeleGrabTheme.surfaceInput)
                        .overlay(
                            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                                .stroke(
                                    focusedField == .aesKeyURL ? TeleGrabTheme.statusAmber : TeleGrabTheme.borderSubtle,
                                    lineWidth: 1
                                )
                        )
                )
            }

            colabOptionsSection

            // Primary local Download & secondary Send to Colab CTAs
            HStack(spacing: TeleGrabTheme.spaceSM) {
                Button {
                    triggerDownload()
                } label: {
                    HStack(spacing: TeleGrabTheme.spaceXS + 2) {
                        if isSubmitting {
                            ProgressView()
                                .tint(.white)
                                .scaleEffect(0.9)
                        } else {
                            Image(systemName: "arrow.down.to.line")
                                .font(.system(size: 15, weight: .semibold))
                        }
                        SwiftUI.Text(ctaButtonTitle)
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, TeleGrabTheme.spaceSM)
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

                Button {
                    triggerSendToColab()
                } label: {
                    HStack(spacing: TeleGrabTheme.spaceXS + 2) {
                        if isSendingToColab {
                            ProgressView()
                                .tint(TeleGrabTheme.accentBlue)
                                .scaleEffect(0.9)
                        } else {
                            Image(systemName: "icloud.and.arrow.up")
                                .font(.system(size: 15, weight: .semibold))
                        }
                        SwiftUI.Text(isSendingToColab ? "Sending..." : "Send to Colab")
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .foregroundColor(TeleGrabTheme.accentBlue)
                    .padding(.horizontal, TeleGrabTheme.spaceSM)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 48)
                    .background(
                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                            .fill(TeleGrabTheme.accentBlueTint)
                            .overlay(
                                RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                                    .stroke(TeleGrabTheme.accentBlue.opacity(0.45), lineWidth: 1)
                            )
                    )
                }
                .buttonStyle(.plain)
                .disabled(isSendingToColab)
                .opacity(isSendingToColab ? 0.8 : 1.0)
            }

            if let errorMessage = activeErrorMessage {
                InlineBannerView(
                    message: errorMessage,
                    actionTitle: (manager.downloadErrorMessage != nil && !manager.authPhase.isAuthorized) ? "Open Settings" : nil,
                    onAction: {
                        dismissKeyboard()
                        selectedTab = .settings
                    },
                    onDismiss: {
                        manager.downloadErrorMessage = nil
                        httpManager.downloadErrorMessage = nil
                        hlsManager.downloadErrorMessage = nil
                    }
                )
            }

            if let successMessage = colabSuccessMessage {
                colabSuccessBanner(message: successMessage)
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

    private var colabOptionsSection: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSM) {
            HStack(spacing: TeleGrabTheme.spaceSM) {
                SwiftUI.Text("COLAB OPTIONS")
                    .font(.system(size: 11, weight: .medium))
                    .tracking(0.5)
                    .foregroundColor(TeleGrabTheme.textSecondary)

                Spacer()

                Button {
                    dismissKeyboard()
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    showColabQueue = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "list.bullet.rectangle")
                            .font(.system(size: 11, weight: .semibold))
                        SwiftUI.Text("Colab Queue")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(TeleGrabTheme.accentBlue)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(TeleGrabTheme.accentBlueTint)
                            .overlay(
                                Capsule()
                                    .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                            )
                    )
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: TeleGrabTheme.spaceSM) {
                HStack(spacing: 4) {
                    ForEach(ColabDownloadMode.allCases) { mode in
                        let isSelected = remoteService.selectedMode == mode
                        Button {
                            remoteService.selectedMode = mode
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } label: {
                            SwiftUI.Text(mode.displayName)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(isSelected ? .white : TeleGrabTheme.textSecondary)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 30)
                                .background(
                                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusXS, style: .continuous)
                                        .fill(isSelected ? TeleGrabTheme.primaryBlue : TeleGrabTheme.surfaceElevated)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                        .fill(TeleGrabTheme.surfaceInput)
                        .overlay(
                            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                                .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                        )
                )

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    ForEach(ColabDownloadQuality.allCases) { quality in
                        let isSelected = remoteService.selectedQuality == quality
                        Button {
                            remoteService.selectedQuality = quality
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        } label: {
                            SwiftUI.Text(quality.displayName)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(isSelected ? TeleGrabTheme.accentBlue : TeleGrabTheme.textSecondary)
                                .padding(.horizontal, 8)
                                .frame(minHeight: 30)
                                .background(
                                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusXS, style: .continuous)
                                        .fill(isSelected ? TeleGrabTheme.accentBlueTint : TeleGrabTheme.surfaceElevated)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                        .fill(TeleGrabTheme.surfaceInput)
                        .overlay(
                            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                                .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                        )
                )
            }

            if let metadata = matchedCapturedMetadata {
                let hasReferer = metadata.referer != nil
                let hasUA = metadata.userAgent != nil
                if hasReferer || hasUA {
                    let labelText: String = {
                        if hasReferer && hasUA {
                            return "Captured Referer & User-Agent ready"
                        } else if hasReferer {
                            return "Captured Referer ready"
                        } else {
                            return "Captured User-Agent ready"
                        }
                    }()
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.shield.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(TeleGrabTheme.statusGreen)
                        SwiftUI.Text(labelText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(TeleGrabTheme.statusGreen)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(TeleGrabTheme.statusGreenBg)
                    )
                }
            }
        }
    }

    private func colabSuccessBanner(message: String) -> some View {
        HStack(alignment: .top, spacing: TeleGrabTheme.spaceSM) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(TeleGrabTheme.statusGreen)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: TeleGrabTheme.spaceXS) {
                SwiftUI.Text(message)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(TeleGrabTheme.statusGreen)
                    .fixedSize(horizontal: false, vertical: true)

                Button("View Queue") {
                    showColabQueue = true
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(TeleGrabTheme.accentBlue)
                .buttonStyle(.plain)
            }

            Spacer(minLength: 4)

            Button {
                colabSuccessMessage = nil
            } label: {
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
                .fill(TeleGrabTheme.statusGreenBg)
                .overlay(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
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
                    ForEach(hlsManager.activeDownloads) { item in
                        ActiveDownloadCard(
                            fileName: item.fileName,
                            detailText: item.detailText,
                            progress: item.progress,
                            percentText: item.percentText,
                            isPaused: item.isPaused,
                            isPauseDisabled: item.isFinalizing,
                            sourceBadge: .hls(totalSegments: item.totalSegments),
                            onTogglePause: {
                                hlsManager.togglePause(id: item.id)
                            },
                            onCancel: {
                                hlsManager.cancelDownload(id: item.id)
                            }
                        )
                    }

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

    private func dismissKeyboard() {
        focusedField = nil
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func pasteFromClipboard() {
        if let pasted = UIPasteboard.general.string, !pasted.isEmpty {
            draftStore.urlText = DownloadURLRouter.cleanInput(pasted)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private func pasteIntoFocusedField() {
        guard let pasted = UIPasteboard.general.string, !pasted.isEmpty else { return }
        switch focusedField {
        case .customFilename:
            let cleaned = TeleGrabFormatters.stripInvalidFileNameCharacters(
                pasted.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            if !cleaned.isEmpty {
                draftStore.customFilename = cleaned
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
        case .aesKeyURL:
            draftStore.customAESKeyURL = DownloadURLRouter.cleanInput(pasted)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .url, .none:
            pasteFromClipboard()
        }
    }

    private func triggerDownload() {
        dismissKeyboard()
        manager.downloadErrorMessage = nil
        httpManager.downloadErrorMessage = nil
        hlsManager.downloadErrorMessage = nil

        let rawURLSnapshot = draftStore.urlText
        let currentName = draftStore.customFilename
        let currentAESKey = draftStore.customAESKeyURL
        let cleanedLink = DownloadURLRouter.cleanInput(rawURLSnapshot)
        let route = DownloadURLRouter.classify(cleanedLink)

        switch route {
        case .telegram(let tgLink):
            Task {
                await manager.startDownload(fromLink: tgLink, customFileName: currentName)
                if manager.downloadErrorMessage == nil {
                    draftStore.clearIfUnchanged(url: rawURLSnapshot, filename: currentName, aesKey: currentAESKey)
                }
            }

        case .hls(let hlsURL):
            Task {
                await hlsManager.startDownload(
                    from: hlsURL,
                    customFileName: currentName,
                    manualKeyURLString: currentAESKey
                )
                if hlsManager.downloadErrorMessage == nil {
                    draftStore.clearIfUnchanged(url: rawURLSnapshot, filename: currentName, aesKey: currentAESKey)
                }
            }

        case .http(let directURL):
            Task {
                await httpManager.startDownload(from: directURL, customFileName: currentName)
                if httpManager.downloadErrorMessage == nil {
                    draftStore.clearIfUnchanged(url: rawURLSnapshot, filename: currentName, aesKey: currentAESKey)
                }
            }

        case .invalid:
            httpManager.downloadErrorMessage = "Enter a valid t.me/... link, .m3u8 playlist URL, or direct http:// / https:// file URL."
        }
    }

    private func resolveColabTargetURL(_ raw: String) -> String? {
        let cleaned = DownloadURLRouter.cleanInput(raw)
        guard !cleaned.isEmpty else { return nil }

        let route = DownloadURLRouter.classify(cleaned)
        switch route {
        case .telegram(let tgLink):
            let normalized = tgLink.contains("://") ? tgLink : "https://\(tgLink)"
            guard let url = URL(string: normalized),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = url.host, !host.isEmpty
            else {
                return nil
            }
            return url.absoluteString
        case .hls(let hlsURL):
            return hlsURL.absoluteString
        case .http(let directURL):
            return directURL.absoluteString
        case .invalid:
            return nil
        }
    }

    private func resolveCapturedMetadata(for urlString: String) -> CapturedColabMetadata? {
        let cleaned = DownloadURLRouter.cleanInput(urlString)
        let stored = draftStore.capturedMetadata(for: cleaned)
        let sniffed = webController.detectedMedia.first {
            DownloadURLRouter.cleanInput($0.url.absoluteString) == cleaned
        }

        if let sniffed {
            let referer = sniffed.referer ?? webController.currentPageURL ?? stored?.referer
            let userAgent = sniffed.userAgent ?? webController.userAgent ?? stored?.userAgent
            let filename = stored?.filename ?? sniffed.fileName
            return CapturedColabMetadata(
                urlString: cleaned,
                filename: filename,
                referer: referer,
                userAgent: userAgent
            )
        }
        return stored
    }

    private func triggerSendToColab() {
        dismissKeyboard()
        colabSuccessMessage = nil
        colabAlertShowsSettingsAction = false

        guard !isSendingToColab else { return }

        guard remoteService.hasConfiguredServer else {
            colabAlertTitle = "Colab Server Not Configured"
            colabAlertMessage = RemoteServerError.missingServerURL.localizedDescription
            colabAlertShowsSettingsAction = true
            return
        }

        let rawURLSnapshot = draftStore.urlText
        guard let targetURL = resolveColabTargetURL(rawURLSnapshot) else {
            colabAlertTitle = "Invalid URL"
            colabAlertMessage = "Enter a valid http://, https://, .m3u8, or t.me/... link to send to the Colab server."
            colabAlertShowsSettingsAction = false
            return
        }

        let metadata = resolveCapturedMetadata(for: targetURL)
        let customNameTrimmed = draftStore.customFilename.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedFilename: String? = customNameTrimmed.isEmpty ? metadata?.filename : customNameTrimmed
        let mode = remoteService.selectedMode.rawValue
        let quality = remoteService.selectedQuality.rawValue
        let referer = metadata?.referer
        let userAgent = metadata?.userAgent

        isSendingToColab = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        Task { @MainActor in
            defer { isSendingToColab = false }
            do {
                let jobID = try await remoteService.sendDownload(
                    url: targetURL,
                    filename: resolvedFilename,
                    mode: mode,
                    quality: quality,
                    referer: referer,
                    userAgent: userAgent
                )
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                colabSuccessMessage = "Queued on Colab (\(mode.uppercased()) · \(quality)) · ID: \(jobID)"
            } catch is CancellationError {
                return
            } catch let remoteError as RemoteServerError {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                colabAlertTitle = "Send to Colab Failed"
                colabAlertMessage = remoteError.localizedDescription
                colabAlertShowsSettingsAction = remoteError.suggestsOpeningSettings
            } catch {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                colabAlertTitle = "Send to Colab Failed"
                colabAlertMessage = error.localizedDescription
                colabAlertShowsSettingsAction = false
            }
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
    case hls(totalSegments: Int)

    var label: String {
        switch self {
        case .telegram:
            return "TG"
        case .http(let threads, let isRanged):
            return (isRanged && threads > 1) ? "HTTP · \(threads)T · BG" : "HTTP · 1T · BG"
        case .hls(let totalSegments):
            return totalSegments > 0 ? "HLS · \(totalSegments) segs" : "HLS"
        }
    }

    var foregroundColor: Color {
        switch self {
        case .telegram:
            return TeleGrabTheme.accentBlue
        case .http:
            return TeleGrabTheme.statusGreen
        case .hls:
            return TeleGrabTheme.statusAmber
        }
    }

    var backgroundColor: Color {
        switch self {
        case .telegram:
            return TeleGrabTheme.accentBlueTint
        case .http:
            return TeleGrabTheme.statusGreenBg
        case .hls:
            return TeleGrabTheme.statusAmberBg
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
    @EnvironmentObject private var webController: WebBrowserController
    @EnvironmentObject private var remoteService: RemoteServerService

    @Binding var showColabQueue: Bool

    @AppStorage("webAdBlockEnabled") private var webAdBlockEnabled: Bool = true
    @AppStorage("hlsOutputFormat") private var hlsOutputFormatRaw: String = HLSOutputFormat.mp4.rawValue

    @State private var phoneInput: String = ""
    @State private var codeInput: String = ""
    @State private var passwordInput: String = ""

    @State private var apiIdInput: String = ""
    @State private var apiHashInput: String = ""
    @State private var credentialsSavedFeedback: Bool = false
    @State private var credentialsValidationError: String?

    @State private var colabURLInput: String = ""
    @State private var showResetSessionAlert: Bool = false
    @State private var showClearDownloadsAlert: Bool = false
    @FocusState private var focusedField: SettingsField?

    private enum SettingsField: Hashable {
        case phone
        case code
        case password
        case apiId
        case apiHash
        case colabServerURL
    }

    var body: some View {
        VStack(spacing: 0) {
            topHeader

            ScrollView {
                VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSection) {
                    telegramAccountSection
                    apiCredentialsSection
                    colabServerSection
                    hlsDownloadsSection
                    webBrowserSection
                    userscriptsSection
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
            colabURLInput = remoteService.colabServerURL
            manager.refreshCompletedFiles()
            webController.reloadUserscripts(reloadCurrentPage: false)
        }
        .onChange(of: focusedField) { newField in
            if newField != .colabServerURL {
                let normalized = RemoteServerService.normalizeBaseURL(colabURLInput)
                if colabURLInput != normalized {
                    colabURLInput = normalized
                }
                remoteService.updateServerURL(normalized)
            }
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
            SwiftUI.Text("This deletes all downloaded media files in the Documents folder while preserving your Telegram session, browsing history, and userscripts.")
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

    private var colabStatusDotColor: Color {
        switch remoteService.connectionState {
        case .connected:
            return TeleGrabTheme.statusGreen
        case .failed:
            return TeleGrabTheme.destructive
        case .testing:
            return TeleGrabTheme.statusAmber
        case .idle:
            return remoteService.hasConfiguredServer ? TeleGrabTheme.accentBlue : TeleGrabTheme.textTertiary
        }
    }

    private var colabStatusLabel: String {
        switch remoteService.connectionState {
        case .connected:
            return "Connected"
        case .failed:
            return "Failed"
        case .testing:
            return "Testing..."
        case .idle:
            return remoteService.hasConfiguredServer ? "Configured" : "Not Set"
        }
    }

    private var colabServerSection: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSM) {
            settingsSectionHeading("COLAB SERVER")

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: TeleGrabTheme.spaceMD) {
                    HStack(spacing: TeleGrabTheme.spaceSM) {
                        Circle()
                            .fill(colabStatusDotColor)
                            .frame(width: 8, height: 8)
                        SwiftUI.Text("Connection")
                            .font(.system(size: 15, weight: .regular))
                            .foregroundColor(TeleGrabTheme.textPrimary)
                    }
                    Spacer()
                    SwiftUI.Text(colabStatusLabel)
                        .font(.system(size: 13, weight: .regular, design: .monospaced))
                        .foregroundColor(colabStatusDotColor)
                }
                .padding(.horizontal, TeleGrabTheme.spaceLG)
                .padding(.vertical, TeleGrabTheme.spaceMD)

                cardDivider

                VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSM) {
                    HStack(spacing: TeleGrabTheme.spaceSM) {
                        TextField(
                            "",
                            text: $colabURLInput,
                            prompt: SwiftUI.Text("https://xxxx.trycloudflare.com")
                                .foregroundColor(TeleGrabTheme.textTertiary)
                        )
                        .font(.system(size: 13, weight: .regular, design: .monospaced))
                        .foregroundColor(TeleGrabTheme.textPrimary)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .focused($focusedField, equals: .colabServerURL)
                        .onChange(of: colabURLInput) { newValue in
                            remoteService.updateServerURL(newValue)
                        }
                        .onSubmit {
                            normalizeColabURLInput()
                            focusedField = nil
                        }

                        if !colabURLInput.isEmpty {
                            Button {
                                colabURLInput = ""
                                remoteService.updateServerURL("")
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 15))
                                    .foregroundColor(TeleGrabTheme.textTertiary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear Colab server URL")
                        }

                        Button {
                            pasteColabURLFromClipboard()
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
                    .frame(minHeight: 46)
                    .padding(.leading, TeleGrabTheme.spaceMD)
                    .padding(.trailing, TeleGrabTheme.spaceXS + 2)
                    .background(
                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                            .fill(TeleGrabTheme.surfaceInput)
                            .overlay(
                                RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                                    .stroke(
                                        focusedField == .colabServerURL ? TeleGrabTheme.accentBlue : TeleGrabTheme.borderSubtle,
                                        lineWidth: 1
                                    )
                            )
                    )

                    SwiftUI.Text("Paste the Cloudflare quick tunnel URL from your Google Colab notebook. Trailing slashes and whitespace are trimmed automatically.")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundColor(TeleGrabTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(TeleGrabTheme.spaceMD)

                cardDivider

                VStack(spacing: TeleGrabTheme.spaceSM) {
                    if case .connected = remoteService.connectionState {
                        HStack(spacing: TeleGrabTheme.spaceSM) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(TeleGrabTheme.statusGreen)
                            SwiftUI.Text("Colab server connected")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(TeleGrabTheme.statusGreen)
                            Spacer()
                        }
                        .padding(TeleGrabTheme.spaceMD)
                        .background(
                            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                                .fill(TeleGrabTheme.statusGreenBg)
                                .overlay(
                                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                                        .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                                )
                        )
                    } else if case .failed(let message) = remoteService.connectionState {
                        HStack(alignment: .top, spacing: TeleGrabTheme.spaceSM) {
                            Image(systemName: "xmark.octagon.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(TeleGrabTheme.destructive)
                                .padding(.top, 1)
                            SwiftUI.Text(message)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(TeleGrabTheme.destructive)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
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

                    PrimaryActionButton(
                        title: remoteService.connectionState == .testing ? "Testing..." : "Test Connection",
                        isLoading: remoteService.connectionState == .testing
                    ) {
                        testColabConnectionTapped()
                    }

                    if remoteService.hasConfiguredServer {
                        Button {
                            focusedField = nil
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            showColabQueue = true
                        } label: {
                            HStack(spacing: TeleGrabTheme.spaceSM) {
                                Image(systemName: "list.bullet.rectangle")
                                    .font(.system(size: 14, weight: .semibold))
                                SwiftUI.Text("Open Colab Queue")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                            .foregroundColor(TeleGrabTheme.accentBlue)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 42)
                            .background(
                                RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                                    .fill(TeleGrabTheme.accentBlueTint)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                                            .stroke(TeleGrabTheme.accentBlue.opacity(0.45), lineWidth: 1)
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(TeleGrabTheme.spaceMD)
            }
            .groupedCardStyle()
        }
    }

    private func normalizeColabURLInput() {
        let normalized = RemoteServerService.normalizeBaseURL(colabURLInput)
        if colabURLInput != normalized {
            colabURLInput = normalized
        }
        remoteService.updateServerURL(normalized)
    }

    private func pasteColabURLFromClipboard() {
        guard let pasted = UIPasteboard.general.string, !pasted.isEmpty else { return }
        let normalized = RemoteServerService.normalizeBaseURL(pasted)
        colabURLInput = normalized
        remoteService.updateServerURL(normalized)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func testColabConnectionTapped() {
        focusedField = nil
        normalizeColabURLInput()
        Task { @MainActor in
            let ok = await remoteService.pingServer()
            UINotificationFeedbackGenerator().notificationOccurred(ok ? .success : .error)
        }
    }

    private var hlsDownloadsSection: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSM) {
            settingsSectionHeading("HLS DOWNLOADS")

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: TeleGrabTheme.spaceMD) {
                    SwiftUI.Text("HLS Output Format")
                        .font(.system(size: 15, weight: .regular))
                        .foregroundColor(TeleGrabTheme.textPrimary)

                    Spacer()

                    Picker("HLS Output Format", selection: $hlsOutputFormatRaw) {
                        ForEach(HLSOutputFormat.allCases) { format in
                            SwiftUI.Text(format.displayName).tag(format.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 120)
                }
                .padding(.horizontal, TeleGrabTheme.spaceLG)
                .padding(.vertical, TeleGrabTheme.spaceMD)

                cardDivider

                SwiftUI.Text("Remuxes HLS streams to MP4 via passthrough; falls back to TS if incompatible.")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundColor(TeleGrabTheme.textSecondary)
                    .padding(.horizontal, TeleGrabTheme.spaceLG)
                    .padding(.vertical, TeleGrabTheme.spaceMD)
            }
            .groupedCardStyle()
        }
    }

    private var webBrowserSection: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSM) {
            settingsSectionHeading("WEB BROWSER")

            VStack(alignment: .leading, spacing: 0) {
                Toggle(
                    isOn: Binding(
                        get: { webAdBlockEnabled },
                        set: { newValue in
                            webAdBlockEnabled = newValue
                            webController.setAdBlockEnabled(newValue, reloadIfLoaded: true)
                        }
                    )
                ) {
                    HStack(spacing: TeleGrabTheme.spaceSM) {
                        Image(systemName: webAdBlockEnabled ? "shield.fill" : "shield.slash")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(webAdBlockEnabled ? TeleGrabTheme.accentBlue : TeleGrabTheme.textSecondary)
                        SwiftUI.Text("Ad & Popup Blocker")
                            .font(.system(size: 15, weight: .regular))
                            .foregroundColor(TeleGrabTheme.textPrimary)
                    }
                }
                .tint(TeleGrabTheme.primaryBlue)
                .padding(.horizontal, TeleGrabTheme.spaceLG)
                .padding(.vertical, TeleGrabTheme.spaceMD)

                cardDivider

                SwiftUI.Text("Blocks ad networks, trackers, overlays, and popunders without affecting video sniffing.")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundColor(TeleGrabTheme.textSecondary)
                    .padding(.horizontal, TeleGrabTheme.spaceLG)
                    .padding(.vertical, TeleGrabTheme.spaceMD)
            }
            .groupedCardStyle()
        }
    }

    private var userscriptsSection: some View {
        UserscriptsSettingsSection(
            userscriptManager: webController.userscriptManager,
            onReload: {
                webController.reloadUserscripts(reloadCurrentPage: true)
            },
            onToggle: { fileName, isEnabled in
                webController.setUserscriptEnabled(
                    fileName: fileName,
                    enabled: isEnabled,
                    reloadIfLoaded: true
                )
            }
        )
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

private struct UserscriptsSettingsSection: View {
    @ObservedObject var userscriptManager: WebUserscriptManager
    let onReload: () -> Void
    let onToggle: (String, Bool) -> Void

    @State private var didJustReload: Bool = false
    @State private var reloadFeedbackTask: Task<Void, Never>?

    private var countLabel: String {
        if userscriptManager.scripts.isEmpty {
            return "0 scripts"
        }
        return "\(userscriptManager.enabledCount)/\(userscriptManager.scripts.count) active"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSM) {
            HStack {
                SwiftUI.Text("USERSCRIPTS")
                    .font(.system(size: 12, weight: .medium))
                    .tracking(0.6)
                    .foregroundColor(TeleGrabTheme.textSecondary)

                Spacer()

                SwiftUI.Text(countLabel)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundColor(TeleGrabTheme.textTertiary)
            }
            .padding(.horizontal, TeleGrabTheme.spaceXS)

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: TeleGrabTheme.spaceSM) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(TeleGrabTheme.accentBlue)
                        .frame(width: 24)

                    VStack(alignment: .leading, spacing: 2) {
                        SwiftUI.Text("Userscripts")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(TeleGrabTheme.textPrimary)

                        SwiftUI.Text("Files › TeleGrab Pro › Userscripts")
                            .font(.system(size: 11, weight: .regular, design: .monospaced))
                            .foregroundColor(TeleGrabTheme.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: TeleGrabTheme.spaceXS)

                    Button {
                        reloadTapped()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: didJustReload ? "checkmark" : "arrow.clockwise")
                                .font(.system(size: 11, weight: .semibold))
                            SwiftUI.Text(didJustReload ? "Reloaded" : "Reload Scripts")
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundColor(didJustReload ? TeleGrabTheme.statusGreen : TeleGrabTheme.accentBlue)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 32)
                        .background(
                            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusXS, style: .continuous)
                                .fill(didJustReload ? TeleGrabTheme.statusGreenBg : TeleGrabTheme.accentBlueTint)
                                .overlay(
                                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusXS, style: .continuous)
                                        .stroke(
                                            (didJustReload ? TeleGrabTheme.statusGreen : TeleGrabTheme.accentBlue).opacity(0.45),
                                            lineWidth: 1
                                        )
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Reload userscripts from Files")
                }
                .padding(.horizontal, TeleGrabTheme.spaceLG)
                .padding(.vertical, TeleGrabTheme.spaceMD)

                divider

                if userscriptManager.scripts.isEmpty {
                    SwiftUI.Text("Add .js or .user.js files into Documents/Userscripts via the iOS Files app, then tap Reload Scripts.")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundColor(TeleGrabTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, TeleGrabTheme.spaceLG)
                        .padding(.vertical, TeleGrabTheme.spaceMD)
                } else {
                    ForEach(Array(userscriptManager.scripts.enumerated()), id: \.element.id) { index, script in
                        scriptRow(script)
                        if index < userscriptManager.scripts.count - 1 {
                            divider
                        }
                    }
                }
            }
            .groupedCardStyle()
        }
        .onDisappear {
            reloadFeedbackTask?.cancel()
            reloadFeedbackTask = nil
        }
    }

    private func scriptRow(_ script: WebUserscript) -> some View {
        HStack(alignment: .center, spacing: TeleGrabTheme.spaceMD) {
            VStack(alignment: .leading, spacing: TeleGrabTheme.spaceXS) {
                HStack(spacing: TeleGrabTheme.spaceXS + 2) {
                    SwiftUI.Text(script.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(script.isEnabled ? TeleGrabTheme.textPrimary : TeleGrabTheme.textSecondary)
                        .lineLimit(1)

                    SwiftUI.Text(script.runAt.badgeLabel)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(script.runAt == .documentStart ? TeleGrabTheme.statusAmber : TeleGrabTheme.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule()
                                .fill(script.runAt == .documentStart ? TeleGrabTheme.statusAmberBg : TeleGrabTheme.surfaceElevated)
                        )
                        .fixedSize()
                }

                SwiftUI.Text(script.fileName)
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundColor(TeleGrabTheme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                SwiftUI.Text("Match: \(script.matchSummary)")
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundColor(TeleGrabTheme.textSecondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }

            Spacer(minLength: TeleGrabTheme.spaceXS)

            Toggle(
                isOn: Binding(
                    get: { script.isEnabled },
                    set: { newValue in
                        onToggle(script.fileName, newValue)
                    }
                )
            ) {
                EmptyView()
            }
            .labelsHidden()
            .tint(TeleGrabTheme.primaryBlue)
            .accessibilityLabel("Enable \(script.name)")
        }
        .padding(.horizontal, TeleGrabTheme.spaceLG)
        .padding(.vertical, TeleGrabTheme.spaceMD)
    }

    private var divider: some View {
        Rectangle()
            .fill(TeleGrabTheme.borderSubtle)
            .frame(height: 1)
    }

    private func reloadTapped() {
        onReload()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        reloadFeedbackTask?.cancel()
        withAnimation(.easeInOut(duration: 0.15)) {
            didJustReload = true
        }
        reloadFeedbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                didJustReload = false
            }
            reloadFeedbackTask = nil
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
            BackgroundKeepAliveManager.shared.suspendForMediaPlayback(true)
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
            let avPlayer = AVPlayer(url: item.url)
            self.player = avPlayer
            avPlayer.play()
        }
        .onDisappear {
            player?.pause()
            player = nil
            BackgroundKeepAliveManager.shared.suspendForMediaPlayback(false)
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

// MARK: - Web Browser & Video Sniffer

enum SniffedMediaKind: String, Equatable {
    case mp4 = "MP4"
    case mov = "MOV"
    case m4v = "M4V"
    case webm = "WEBM"
    case mkv = "MKV"
    case m3u8 = "M3U8"
    case audio = "AUDIO"
    case video = "VIDEO"

    var isHLS: Bool {
        self == .m3u8
    }

    var isAVPlayerSupported: Bool {
        switch self {
        case .webm, .mkv:
            return false
        default:
            return true
        }
    }

    var badgeForeground: Color {
        isHLS ? TeleGrabTheme.statusAmber : TeleGrabTheme.statusGreen
    }

    var badgeBackground: Color {
        isHLS ? TeleGrabTheme.statusAmberBg : TeleGrabTheme.statusGreenBg
    }

    static let ignoredExtensions: Set<String> = [
        "ts", "m4s", "vtt", "srt", "ass", "sub",
        "jpg", "jpeg", "png", "webp", "gif", "svg", "ico", "avif",
        "js", "mjs", "css", "woff", "woff2", "ttf", "otf",
        "json", "xml", "map", "wasm"
    ]

    static func detect(url: URL, mimeType: String, sourceHint: String) -> SniffedMediaKind? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }

        let ext = url.pathExtension.lowercased()
        if !ext.isEmpty && ignoredExtensions.contains(ext) {
            return nil
        }

        switch ext {
        case "m3u8": return .m3u8
        case "mp4": return .mp4
        case "mov": return .mov
        case "m4v": return .m4v
        case "webm": return .webm
        case "mkv": return .mkv
        case "avi", "3gp", "flv", "wmv": return .video
        case "mp3", "m4a", "aac", "ogg", "wav", "flac": return .audio
        default: break
        }

        let lowerURL = url.absoluteString.lowercased()
        if lowerURL.contains(".m3u8") { return .m3u8 }
        if lowerURL.contains(".mp4") { return .mp4 }
        if lowerURL.contains(".mov") { return .mov }
        if lowerURL.contains(".m4v") { return .m4v }
        if lowerURL.contains(".webm") { return .webm }
        if lowerURL.contains(".mkv") { return .mkv }

        let baseMime = mimeType
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .components(separatedBy: ";")
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if baseMime.contains("mpegurl") || baseMime == "application/x-mpegurl" || baseMime == "application/vnd.apple.mpegurl" {
            return .m3u8
        }
        switch baseMime {
        case "video/mp4": return .mp4
        case "video/quicktime": return .mov
        case "video/x-m4v": return .m4v
        case "video/webm": return .webm
        case "video/x-matroska": return .mkv
        default: break
        }
        if baseMime.hasPrefix("video/") { return .video }
        if baseMime.hasPrefix("audio/") { return .audio }

        let lowerSource = sourceHint.lowercased()
        if (lowerSource == "video" || lowerSource == "source") && ext != "html" && ext != "htm" {
            return .video
        }

        return nil
    }
}

struct SniffedMediaItem: Identifiable, Equatable {
    let id: String
    let url: URL
    let kind: SniffedMediaKind
    let fileName: String
    let mimeType: String
    let detectionSource: String
    var mediaTitle: String?
    var pageTitle: String?
    let referer: String?
    let userAgent: String?
    let detectedAt: Foundation.Date

    var displayTitle: String? {
        let candidates = [mediaTitle, pageTitle]
        for candidate in candidates {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    var preferredDownloadExtension: String {
        switch kind {
        case .mp4, .video:
            return "mp4"
        case .mov:
            return "mov"
        case .m4v:
            return "m4v"
        case .webm:
            return "webm"
        case .mkv:
            return "mkv"
        case .m3u8:
            let raw = UserDefaults.standard.string(forKey: HLSDownloadManager.outputFormatDefaultsKey) ?? HLSOutputFormat.mp4.rawValue
            return (HLSOutputFormat(rawValue: raw) ?? .mp4).rawValue
        case .audio:
            let ext = url.pathExtension.lowercased()
            return ext.isEmpty ? "m4a" : ext
        }
    }

    var defaultEditableStem: String {
        TeleGrabFormatters.defaultEditableStem(from: fileName, requiredExtension: preferredDownloadExtension)
    }

    var sourceLabel: String {
        switch detectionSource.lowercased() {
        case "video", "source", "media-event":
            return "HTML5 Video"
        case "fetch":
            return "Fetch"
        case "xhr":
            return "XHR"
        case "performance":
            return "Resource"
        case "navigation":
            return "Navigation"
        default:
            return "Detected"
        }
    }
}

@MainActor
private final class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

private enum WebSnifferScripts {
    static let handlerName = "telegrabMediaSniffer"

    static let snifferSource: String = #"""
(function() {
  if (window.__telegrabSnifferInstalled) return;
  window.__telegrabSnifferInstalled = true;

  var seen = Object.create(null);
  var ignoredExtRe = /\.(ts|m4s|vtt|srt|ass|sub|jpg|jpeg|png|webp|gif|svg|ico|avif|js|mjs|css|woff|woff2|ttf|otf|json|xml|map|wasm)(\?|#|$)/i;
  var mediaExtRe = /\.(m3u8|mp4|mov|m4v|webm|mkv)(\?|#|$)/i;
  var mediaMimeRe = /(mpegurl|video\/(mp4|quicktime|webm|x-matroska|x-m4v)|^video\/)/i;
  var titleAttrs = ['title', 'aria-label', 'alt', 'data-title', 'data-video-title', 'data-name'];

  function cleanText(raw) {
    if (!raw || typeof raw !== 'string') return '';
    var normalized = raw.replace(/\s+/g, ' ').trim();
    if (!normalized) return '';
    return normalized.length > 160 ? normalized.slice(0, 160).trim() : normalized;
  }

  function readElementLabel(node) {
    try {
      if (!node || typeof node.getAttribute !== 'function') return '';
      for (var i = 0; i < titleAttrs.length; i++) {
        var val = cleanText(node.getAttribute(titleAttrs[i]));
        if (val) return val;
      }
      var labelledBy = cleanText(node.getAttribute('aria-labelledby'));
      if (labelledBy && document && typeof document.getElementById === 'function') {
        var ids = labelledBy.split(/\s+/);
        var parts = [];
        for (var j = 0; j < ids.length; j++) {
          var refEl = document.getElementById(ids[j]);
          if (refEl && refEl.textContent) {
            var refText = cleanText(refEl.textContent);
            if (refText) parts.push(refText);
          }
        }
        var combined = cleanText(parts.join(' '));
        if (combined) return combined;
      }
    } catch (_) {}
    return '';
  }

  function extractMediaTitle(el) {
    try {
      if (!el || !el.tagName) return '';
      var label = readElementLabel(el);
      if (label) return label;
      var tag = el.tagName.toLowerCase();
      if (tag === 'source' && el.parentElement && el.parentElement.tagName && el.parentElement.tagName.toLowerCase() === 'video') {
        var parentLabel = readElementLabel(el.parentElement);
        if (parentLabel) return parentLabel;
      }
      if (typeof el.closest === 'function') {
        var fig = el.closest('figure');
        if (fig && typeof fig.querySelector === 'function') {
          var cap = fig.querySelector('figcaption');
          if (cap && cap.textContent) {
            var capText = cleanText(cap.textContent);
            if (capText) return capText;
          }
        }
      }
    } catch (_) {}
    return '';
  }

  function resolveURL(raw) {
    if (!raw || typeof raw !== 'string') return null;
    var trimmed = raw.trim();
    if (!trimmed) return null;
    if (/^(blob:|data:|javascript:|about:|mailto:|tel:)/i.test(trimmed)) return null;
    try {
      var parsed = new URL(trimmed, window.location.href);
      if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') return null;
      if (ignoredExtRe.test(parsed.pathname)) return null;
      return parsed.href;
    } catch (_) {
      return null;
    }
  }

  function findMatchingVideoTitle(resolvedUrl) {
    try {
      if (!document || typeof document.querySelectorAll !== 'function') return '';
      var videos = document.querySelectorAll('video');
      for (var i = 0; i < videos.length; i++) {
        var v = videos[i];
        var candidates = [v.currentSrc, v.src];
        if (typeof v.getAttribute === 'function') {
          candidates.push(v.getAttribute('src'));
          candidates.push(v.getAttribute('data-src'));
        }
        if (typeof v.querySelectorAll === 'function') {
          var sources = v.querySelectorAll('source');
          for (var j = 0; j < sources.length; j++) {
            var s = sources[j];
            candidates.push(s.currentSrc, s.src);
            if (typeof s.getAttribute === 'function') {
              candidates.push(s.getAttribute('src'));
              candidates.push(s.getAttribute('data-src'));
            }
          }
        }
        for (var k = 0; k < candidates.length; k++) {
          if (candidates[k] && resolveURL(candidates[k]) === resolvedUrl) {
            var matchTitle = extractMediaTitle(v);
            if (matchTitle) return matchTitle;
          }
        }
      }
      if (videos.length === 1) {
        return extractMediaTitle(videos[0]);
      }
    } catch (_) {}
    return '';
  }

  function getBestPageTitle() {
    try {
      if (!document) return '';
      var docTitle = cleanText(document.title);
      if (docTitle) return docTitle;
      if (typeof document.querySelector === 'function') {
        var selectors = [
          'meta[property="og:title"]',
          'meta[name="twitter:title"]',
          'meta[name="title"]'
        ];
        for (var i = 0; i < selectors.length; i++) {
          var meta = document.querySelector(selectors[i]);
          if (meta && typeof meta.getAttribute === 'function') {
            var content = cleanText(meta.getAttribute('content'));
            if (content) return content;
          }
        }
        var h1 = document.querySelector('h1');
        if (h1 && h1.textContent) {
          var h1Text = cleanText(h1.textContent);
          if (h1Text) return h1Text;
        }
      }
    } catch (_) {}
    return '';
  }

  function isMediaURL(u) {
    if (!u) return false;
    return mediaExtRe.test(u) || /\.m3u8\b/i.test(u);
  }

  function isMediaMime(ct) {
    if (!ct || typeof ct !== 'string') return false;
    return mediaMimeRe.test(ct.toLowerCase());
  }

  function report(rawUrl, mimeType, source, forceAllow, explicitMediaTitle) {
    try {
      var resolved = resolveURL(rawUrl);
      if (!resolved) return;
      var ct = (typeof mimeType === 'string') ? mimeType : '';
      if (!forceAllow && !isMediaURL(resolved) && !isMediaMime(ct)) return;

      var mediaTitle = cleanText(explicitMediaTitle) || findMatchingVideoTitle(resolved);
      var pageTitle = getBestPageTitle();
      var prev = seen[resolved];
      if (prev) {
        var gainedMediaTitle = !prev.hasMediaTitle && !!mediaTitle;
        var gainedPageTitle = !prev.hasPageTitle && !!pageTitle;
        if (!gainedMediaTitle && !gainedPageTitle) return;
        prev.hasMediaTitle = prev.hasMediaTitle || !!mediaTitle;
        prev.hasPageTitle = prev.hasPageTitle || !!pageTitle;
      } else {
        seen[resolved] = {
          hasMediaTitle: !!mediaTitle,
          hasPageTitle: !!pageTitle
        };
      }

      var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.telegrabMediaSniffer;
      if (!handler || typeof handler.postMessage !== 'function') return;

      handler.postMessage({
        url: resolved,
        mimeType: ct,
        source: source || 'unknown',
        mediaTitle: mediaTitle,
        pageTitle: pageTitle,
        pageURL: window.location ? String(window.location.href) : ''
      });
    } catch (_) {}
  }

  function inspectMediaElement(el, source) {
    try {
      if (!el || !el.tagName) return;
      var tag = el.tagName.toLowerCase();
      if (tag !== 'video' && tag !== 'source') return;
      var typeAttr = (typeof el.getAttribute === 'function') ? (el.getAttribute('type') || '') : '';
      var elTitle = extractMediaTitle(el);
      if (el.currentSrc) report(el.currentSrc, typeAttr, source || tag, true, elTitle);
      if (el.src) report(el.src, typeAttr, source || tag, true, elTitle);
      if (typeof el.getAttribute === 'function') {
        var attrSrc = el.getAttribute('src');
        if (attrSrc) report(attrSrc, typeAttr, source || tag, true, elTitle);
        var dataSrc = el.getAttribute('data-src');
        if (dataSrc) report(dataSrc, typeAttr, source || tag, false, elTitle);
      }
      if (el.dataset && el.dataset.src) {
        report(el.dataset.src, typeAttr, source || tag, false, elTitle);
      }
    } catch (_) {}
  }

  function scanDOM() {
    try {
      if (!document || !document.querySelectorAll) return;
      var nodes = document.querySelectorAll('video, source');
      for (var i = 0; i < nodes.length; i++) {
        inspectMediaElement(nodes[i], nodes[i].tagName.toLowerCase());
      }
    } catch (_) {}
  }

  function scanPerformanceEntries() {
    try {
      if (!window.performance || typeof performance.getEntriesByType !== 'function') return;
      var entries = performance.getEntriesByType('resource');
      for (var i = 0; i < entries.length; i++) {
        if (entries[i] && entries[i].name) {
          report(entries[i].name, '', 'performance', false);
        }
      }
    } catch (_) {}
  }

  window.__telegrabRescanMedia = function() {
    scanDOM();
    scanPerformanceEntries();
  };

  // 1. Hook HTML5 media events in capture phase
  ['loadstart', 'loadedmetadata', 'play', 'canplay'].forEach(function(evtName) {
    try {
      document.addEventListener(evtName, function(evt) {
        if (evt && evt.target) inspectMediaElement(evt.target, 'media-event');
      }, true);
    } catch (_) {}
  });

  // 2. Hook Element.prototype.setAttribute for dynamic video/source src and title assignments
  try {
    var origSetAttribute = Element.prototype.setAttribute;
    Element.prototype.setAttribute = function(name, value) {
      var res = origSetAttribute.apply(this, arguments);
      try {
        if (this && this.tagName && typeof name === 'string') {
          var attr = name.toLowerCase();
          var tag = this.tagName.toLowerCase();
          if (tag === 'video' || tag === 'source') {
            if (attr === 'src') {
              report(String(value || ''), this.getAttribute('type') || '', tag, true, extractMediaTitle(this));
            } else if (attr === 'title' || attr === 'aria-label' || attr === 'alt' || attr === 'data-title') {
              inspectMediaElement(this, tag);
            }
          }
        }
      } catch (_) {}
      return res;
    };
  } catch (_) {}

  // 3. Hook window.fetch
  try {
    if (typeof window.fetch === 'function') {
      var origFetch = window.fetch;
      window.fetch = function(input, init) {
        var reqUrl = '';
        try {
          reqUrl = (typeof input === 'string') ? input : ((input && input.url) ? input.url : '');
          if (reqUrl) report(reqUrl, '', 'fetch', false);
        } catch (_) {}
        var promise = origFetch.apply(this, arguments);
        try {
          if (promise && typeof promise.then === 'function') {
            promise.then(function(response) {
              try {
                if (!response) return;
                var ct = (response.headers && typeof response.headers.get === 'function') ? (response.headers.get('content-type') || '') : '';
                report(response.url || reqUrl, ct, 'fetch', false);
              } catch (_) {}
            }).catch(function() {});
          }
        } catch (_) {}
        return promise;
      };
    }
  } catch (_) {}

  // 4. Hook XMLHttpRequest
  try {
    if (window.XMLHttpRequest && XMLHttpRequest.prototype) {
      var origOpen = XMLHttpRequest.prototype.open;
      var origSend = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.open = function(method, url) {
        try {
          this.__tgUrl = (url !== undefined && url !== null) ? String(url) : '';
          if (this.__tgUrl) report(this.__tgUrl, '', 'xhr', false);
        } catch (_) {}
        return origOpen.apply(this, arguments);
      };
      XMLHttpRequest.prototype.send = function() {
        try {
          var xhr = this;
          xhr.addEventListener('readystatechange', function() {
            try {
              if (xhr.readyState >= 2) {
                var ct = '';
                try { ct = xhr.getResponseHeader('content-type') || ''; } catch (_) {}
                report(xhr.responseURL || xhr.__tgUrl || '', ct, 'xhr', false);
              }
            } catch (_) {}
          });
        } catch (_) {}
        return origSend.apply(this, arguments);
      };
    }
  } catch (_) {}

  // 5. Observe Resource Timing entries
  try {
    if (typeof PerformanceObserver === 'function') {
      var perfObserver = new PerformanceObserver(function(list) {
        try {
          var entries = list.getEntries();
          for (var i = 0; i < entries.length; i++) {
            if (entries[i] && entries[i].name) {
              report(entries[i].name, '', 'performance', false);
            }
          }
        } catch (_) {}
      });
      perfObserver.observe({ type: 'resource', buffered: true });
    }
  } catch (_) {}

  // 6. Throttled MutationObserver for dynamically injected video/source nodes
  try {
    var scanTimer = null;
    var scheduleScan = function() {
      if (scanTimer) return;
      scanTimer = setTimeout(function() {
        scanTimer = null;
        scanDOM();
      }, 250);
    };

    var startObserver = function() {
      var root = document.documentElement || document.body;
      if (!root || typeof MutationObserver !== 'function') return;
      var mo = new MutationObserver(scheduleScan);
      mo.observe(root, {
        childList: true,
        subtree: true,
        attributes: true,
        attributeFilter: ['src', 'data-src', 'title', 'aria-label', 'alt', 'data-title']
      });
      scanDOM();
      scanPerformanceEntries();
    };

    if (document.readyState === 'loading') {
      document.addEventListener('DOMContentLoaded', startObserver, { once: true });
    } else {
      startObserver();
    }
    window.addEventListener('load', function() {
      scanDOM();
      scanPerformanceEntries();
    });
  } catch (_) {}
})();
"""#
}

private enum WebAdBlockerRules {
    static let ruleListIdentifier = "TeleGrabAdBlockRulesV1"

    static let blockedDomains: [String] = [
        "doubleclick.net",
        "googlesyndication.com",
        "googleadservices.com",
        "adservice.google.com",
        "googletagmanager.com",
        "google-analytics.com",
        "taboola.com",
        "outbrain.com",
        "popads.net",
        "popcash.net",
        "propellerads.com",
        "exoclick.com",
        "exosrv.com",
        "juicyads.com",
        "adsterra.com",
        "highperformanceformat.com",
        "profitablegate.com",
        "onclickads.net",
        "trafficjunky.net",
        "trafficstars.com",
        "mgid.com",
        "revcontent.com",
        "criteo.com",
        "criteo.net",
        "amazon-adsystem.com",
        "adnxs.com",
        "rubiconproject.com",
        "pubmatic.com",
        "openx.net",
        "quantserve.com",
        "scorecardresearch.com",
        "moatads.com",
        "clickadu.com",
        "hilltopads.net",
        "adspyglass.com",
        "tsyndicate.com",
        "realsrv.com",
        "magsrv.com",
        "acscdn.com",
        "adtng.com",
        "histats.com",
        "bidswitch.net"
    ]

    static let suspiciousPathTokens: [String] = [
        "/popunder",
        "/afu.php",
        "/pop.js",
        "/jump/next.php"
    ]

    static let cssHideSelector =
        "ins.adsbygoogle, [id^=\"google_ads_iframe\"], [id^=\"div-gpt-ad\"], .adsbygoogle, .ad-banner, .ad-container, .ad-wrapper, .ads-container, .sponsored-ad, .taboola-widget, #taboola-below-article-thumbnails, .OUTBRAIN, .outbrain-widget, [data-ad-slot], [data-ad-client], iframe[src*=\"doubleclick.net\"], iframe[src*=\"googlesyndication.com\"], iframe[src*=\"exoclick.com\"], iframe[src*=\"juicyads.com\"], iframe[src*=\"adsterra.com\"], iframe[src*=\"popads.net\"]"

    static var ruleListJSON: String {
        var rules: [[String: Any]] = blockedDomains.map { domain in
            let escaped = domain.replacingOccurrences(of: ".", with: "\\.")
            return [
                "trigger": ["url-filter": "^https?://([a-z0-9-]+\\.)*\(escaped)/"],
                "action": ["type": "block"]
            ]
        }
        rules.append([
            "trigger": ["url-filter": ".*"],
            "action": [
                "type": "css-display-none",
                "selector": cssHideSelector
            ]
        ])
        guard let data = try? JSONSerialization.data(withJSONObject: rules, options: []),
              let json = String(data: data, encoding: .utf8)
        else {
            return "[]"
        }
        return json
    }

    static func isBlockedAdHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return blockedDomains.contains { domain in
            lower == domain || lower.hasSuffix(".\(domain)")
        }
    }

    static func isSuspiciousPopunderURL(_ url: URL) -> Bool {
        let lowerPath = url.path.lowercased()
        return suspiciousPathTokens.contains { lowerPath.contains($0) }
    }

    static func isSameSite(_ hostA: String?, _ hostB: String?) -> Bool {
        guard let a = hostA?.lowercased(), let b = hostB?.lowercased(), !a.isEmpty, !b.isEmpty else {
            return false
        }
        if a == b { return true }
        let baseDomain: (String) -> String = { host in
            let parts = host.split(separator: ".")
            guard parts.count >= 2 else { return host }
            return parts.suffix(2).joined(separator: ".")
        }
        return baseDomain(a) == baseDomain(b)
    }
}

@MainActor
final class WebBrowserController: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    static let adBlockDefaultsKey: String = "webAdBlockEnabled"

    @Published var addressText: String = ""
    @Published var currentPageURL: String?
    @Published var pageTitle: String = ""
    @Published var isLoading: Bool = false
    @Published var estimatedProgress: Double = 0
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var hasLoadedPage: Bool = false
    @Published var detectedMedia: [SniffedMediaItem] = []
    @Published var shouldOpenMediaSheet: Bool = false
    @Published var userAgent: String?
    @Published var isAdBlockEnabled: Bool

    let webView: WKWebView
    let historyStore = WebHistoryStore()
    let userscriptManager = WebUserscriptManager()

    private var kvoObservations: [NSKeyValueObservation] = []
    private var initiatingPageURL: String?
    private var lastCommittedMainURL: String?
    private var seenMediaIDs: Set<String> = []
    private var compiledAdBlockRuleList: WKContentRuleList?
    private var isAdBlockRuleListAttached: Bool = false
    private static let maxDetectedItems: Int = 50

    override init() {
        UserDefaults.standard.register(defaults: [Self.adBlockDefaultsKey: true])
        self.isAdBlockEnabled = UserDefaults.standard.bool(forKey: Self.adBlockDefaultsKey)

        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all

        let userContentController = WKUserContentController()
        let snifferScript = WKUserScript(
            source: WebSnifferScripts.snifferSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        userContentController.addUserScript(snifferScript)
        config.userContentController = userContentController

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.allowsBackForwardNavigationGestures = true
        wv.isOpaque = false
        wv.backgroundColor = .black
        wv.scrollView.backgroundColor = .black
        self.webView = wv

        super.init()

        let proxy = WeakScriptMessageProxy(target: self)
        userContentController.add(proxy, name: WebSnifferScripts.handlerName)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        setupObservers()
        userscriptManager.ensureDirectoryExists()
        _ = userscriptManager.reloadScripts()
        syncUserScripts()
        if isAdBlockEnabled {
            compileAndSyncAdBlockRuleList(reloadAfter: false)
        }
    }

    private func makeSnifferUserScript() -> WKUserScript {
        WKUserScript(
            source: WebSnifferScripts.snifferSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
    }

    func syncUserScripts() {
        let controller = webView.configuration.userContentController
        // WKUserContentController has no per-script removal API, so always re-add the Web Sniffer first.
        // Script message handlers and content rule lists (AdBlock) remain untouched.
        controller.removeAllUserScripts()
        controller.addUserScript(makeSnifferUserScript())
        for script in userscriptManager.enabledScripts {
            controller.addUserScript(userscriptManager.makeWKUserScript(for: script))
        }
    }

    func prepareUserscriptsOnWebTabStart() {
        userscriptManager.ensureDirectoryExists()
        if userscriptManager.reloadScripts() {
            syncUserScripts()
        }
    }

    func reloadUserscripts(reloadCurrentPage: Bool) {
        userscriptManager.ensureDirectoryExists()
        _ = userscriptManager.reloadScripts()
        syncUserScripts()
        if reloadCurrentPage && hasLoadedPage {
            webView.reload()
        }
    }

    func setUserscriptEnabled(fileName: String, enabled: Bool, reloadIfLoaded: Bool = true) {
        let changed = userscriptManager.setEnabled(enabled, forFileName: fileName)
        guard changed else { return }
        syncUserScripts()
        if reloadIfLoaded && hasLoadedPage {
            webView.reload()
        }
    }

    func setAdBlockEnabled(_ enabled: Bool, reloadIfLoaded: Bool = true) {
        let changed = (isAdBlockEnabled != enabled)
        isAdBlockEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.adBlockDefaultsKey)

        let shouldReload = reloadIfLoaded && hasLoadedPage && changed
        if enabled {
            compileAndSyncAdBlockRuleList(reloadAfter: shouldReload)
        } else {
            // Only remove content rule lists so WKUserScript media sniffer remains active.
            webView.configuration.userContentController.removeAllContentRuleLists()
            isAdBlockRuleListAttached = false
            if shouldReload {
                webView.reload()
            }
        }
    }

    private func compileAndSyncAdBlockRuleList(reloadAfter: Bool) {
        if let compiledAdBlockRuleList {
            applyAdBlockState(using: compiledAdBlockRuleList, reloadAfter: reloadAfter)
            return
        }
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: WebAdBlockerRules.ruleListIdentifier,
            encodedContentRuleList: WebAdBlockerRules.ruleListJSON
        ) { [weak self] ruleList, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let ruleList {
                    self.compiledAdBlockRuleList = ruleList
                    self.applyAdBlockState(using: ruleList, reloadAfter: reloadAfter)
                }
            }
        }
    }

    private func applyAdBlockState(using ruleList: WKContentRuleList, reloadAfter: Bool) {
        let controller = webView.configuration.userContentController
        if isAdBlockEnabled {
            if !isAdBlockRuleListAttached {
                controller.add(ruleList)
                isAdBlockRuleListAttached = true
            }
        } else {
            controller.removeAllContentRuleLists()
            isAdBlockRuleListAttached = false
        }
        if reloadAfter && hasLoadedPage {
            webView.reload()
        }
    }

    deinit {
        kvoObservations.forEach { $0.invalidate() }
    }

    private func setupObservers() {
        kvoObservations = [
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.estimatedProgress = self.webView.estimatedProgress
                }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isLoading = self.webView.isLoading
                }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.canGoBack = self.webView.canGoBack
                }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.canGoForward = self.webView.canGoForward
                }
            },
            webView.observe(\.url, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let urlString = self.webView.url?.absoluteString, urlString != "about:blank" {
                        self.currentPageURL = urlString
                        self.addressText = urlString
                    }
                }
            },
            webView.observe(\.title, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.pageTitle = self.webView.title ?? ""
                    self.backfillMissingPageTitleIfNeeded(self.pageTitle)
                    if let urlString = self.webView.url?.absoluteString,
                       urlString != "about:blank",
                       !self.pageTitle.isEmpty {
                        self.historyStore.updateLatestTitleIfMatching(url: urlString, title: self.pageTitle)
                    }
                }
            }
        ]
    }

    // MARK: - Navigation Actions

    func loadAddress(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let resolvedURL: URL?
        if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
            resolvedURL = URL(string: trimmed)
                ?? trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:))
        } else if !trimmed.contains(" ") && trimmed.contains(".") {
            let candidate = "https://\(trimmed)"
            resolvedURL = URL(string: candidate)
                ?? candidate.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:))
        } else {
            let query = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            resolvedURL = URL(string: "https://www.google.com/search?q=\(query)")
        }

        guard let url = resolvedURL,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            return
        }

        hasLoadedPage = true
        addressText = url.absoluteString
        webView.load(URLRequest(url: url))
    }

    func goBack() {
        if webView.canGoBack {
            webView.goBack()
        }
    }

    func goForward() {
        if webView.canGoForward {
            webView.goForward()
        }
    }

    func reloadOrStop() {
        if isLoading {
            webView.stopLoading()
        } else {
            webView.reload()
        }
    }

    func rescanPageMedia() {
        webView.evaluateJavaScript("if (typeof window.__telegrabRescanMedia === 'function') { window.__telegrabRescanMedia(); }", completionHandler: nil)
    }

    func clearDetectedMedia() {
        detectedMedia.removeAll()
        seenMediaIDs.removeAll()
    }

    private func fetchUserAgentIfNeeded() async -> String? {
        if let userAgent, !userAgent.isEmpty {
            return userAgent
        }
        let fetched: String? = await withCheckedContinuation { continuation in
            webView.evaluateJavaScript("navigator.userAgent") { result, _ in
                continuation.resume(returning: result as? String)
            }
        }
        if let fetched, !fetched.isEmpty {
            self.userAgent = fetched
        }
        return fetched ?? webView.customUserAgent
    }

    func buildRequestHeaders(for item: SniffedMediaItem) async -> [String: String] {
        var headers: [String: String] = [:]

        if let referer = item.referer ?? currentPageURL ?? initiatingPageURL,
           let refererURL = URL(string: referer),
           let scheme = refererURL.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            headers["Referer"] = referer
        }

        if let ua = item.userAgent, !ua.isEmpty {
            headers["User-Agent"] = ua
        } else if let ua = await fetchUserAgentIfNeeded(), !ua.isEmpty {
            headers["User-Agent"] = ua
        }

        let allCookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }

        if let targetHost = item.url.host?.lowercased(), !allCookies.isEmpty {
            let matching = allCookies.filter { cookie in
                let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                guard !domain.isEmpty else { return false }
                return targetHost == domain || targetHost.hasSuffix(".\(domain)")
            }
            if !matching.isEmpty {
                headers["Cookie"] = matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            }
        }

        return headers
    }

    // MARK: - Media Recording

    private static let genericMediaTitleLabels: Set<String> = [
        "video", "video player", "player", "media", "html5 video", "play", "audio"
    ]

    private func cleanDisplayTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed = raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(140)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func meaningfulMediaTitle(_ raw: String?) -> String? {
        guard let cleaned = cleanDisplayTitle(raw) else { return nil }
        if Self.genericMediaTitleLabels.contains(cleaned.lowercased()) {
            return nil
        }
        return cleaned
    }

    private func backfillMissingPageTitleIfNeeded(_ rawTitle: String) {
        guard let cleaned = cleanDisplayTitle(rawTitle) else { return }
        for idx in detectedMedia.indices where detectedMedia[idx].pageTitle == nil {
            detectedMedia[idx].pageTitle = cleaned
        }
    }

    private func recordMedia(
        url: URL,
        mimeType: String,
        source: String,
        pageURL: String?,
        suggestedName: String? = nil,
        mediaTitle: String? = nil,
        pageTitle: String? = nil
    ) {
        guard let kind = SniffedMediaKind.detect(url: url, mimeType: mimeType, sourceHint: source) else {
            return
        }

        let displayMediaTitle = meaningfulMediaTitle(mediaTitle)
        let displayPageTitle = cleanDisplayTitle(pageTitle)

        let normalizedID = url.absoluteString
        if seenMediaIDs.contains(normalizedID) {
            if let index = detectedMedia.firstIndex(where: { $0.id == normalizedID }) {
                if detectedMedia[index].mediaTitle == nil, let displayMediaTitle {
                    detectedMedia[index].mediaTitle = displayMediaTitle
                }
                if detectedMedia[index].pageTitle == nil, let displayPageTitle {
                    detectedMedia[index].pageTitle = displayPageTitle
                }
            }
            return
        }
        seenMediaIDs.insert(normalizedID)

        let requiredExt: String = {
            switch kind {
            case .mp4, .video:
                return "mp4"
            case .mov:
                return "mov"
            case .m4v:
                return "m4v"
            case .webm:
                return "webm"
            case .mkv:
                return "mkv"
            case .m3u8:
                let raw = UserDefaults.standard.string(forKey: HLSDownloadManager.outputFormatDefaultsKey) ?? HLSOutputFormat.mp4.rawValue
                return (HLSOutputFormat(rawValue: raw) ?? .mp4).rawValue
            case .audio:
                let ext = url.pathExtension.lowercased()
                return ext.isEmpty ? "m4a" : ext
            }
        }()

        let genericNames: Set<String> = [
            "", "index", "master", "playlist", "stream", "video", "manifest",
            "chunklist", "media", "watch", "play", "player", "download", "file",
            "hls", "live", "source", "embed", "unknown"
        ]
        let isMeaningful: (String) -> Bool = { raw in
            let stem = TeleGrabFormatters.defaultEditableStem(from: raw, requiredExtension: requiredExt).lowercased()
            return !stem.isEmpty && !genericNames.contains(stem)
        }

        let cleanSuggested = suggestedName.map { $0.removingPercentEncoding ?? $0 }
            .map { TeleGrabFormatters.sanitizeFileName($0) } ?? ""
        let rawLeaf = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        let cleanLeaf = (rawLeaf == "/") ? "" : TeleGrabFormatters.sanitizeFileName(rawLeaf)
        let sanitizedMediaTitle = displayMediaTitle.map {
            String(TeleGrabFormatters.sanitizeFileName($0).prefix(80)).trimmingCharacters(in: .whitespacesAndNewlines)
        } ?? ""
        let sanitizedPageTitle = displayPageTitle.map {
            String(TeleGrabFormatters.sanitizeFileName($0).prefix(80)).trimmingCharacters(in: .whitespacesAndNewlines)
        } ?? ""

        let chosenDefault: String
        if !cleanSuggested.isEmpty && isMeaningful(cleanSuggested) {
            chosenDefault = cleanSuggested
        } else if !cleanLeaf.isEmpty && isMeaningful(cleanLeaf) {
            chosenDefault = cleanLeaf
        } else if !sanitizedMediaTitle.isEmpty {
            chosenDefault = sanitizedMediaTitle
        } else if !sanitizedPageTitle.isEmpty {
            chosenDefault = sanitizedPageTitle
        } else if !cleanLeaf.isEmpty {
            chosenDefault = cleanLeaf
        } else {
            chosenDefault = "media_\(detectedMedia.count + 1)"
        }

        let displayName = TeleGrabFormatters.resolvedDownloadFileName(
            customInput: "",
            defaultFileName: chosenDefault,
            requiredExtension: requiredExt
        )

        let item = SniffedMediaItem(
            id: normalizedID,
            url: url,
            kind: kind,
            fileName: displayName,
            mimeType: mimeType,
            detectionSource: source,
            mediaTitle: displayMediaTitle,
            pageTitle: displayPageTitle,
            referer: pageURL ?? currentPageURL ?? initiatingPageURL,
            userAgent: userAgent,
            detectedAt: Foundation.Date()
        )

        detectedMedia.insert(item, at: 0)
        if detectedMedia.count > Self.maxDetectedItems {
            let removed = detectedMedia.removeLast()
            seenMediaIDs.remove(removed.id)
        }
    }

    private func isDifferentPage(oldURLString: String?, newURL: URL?) -> Bool {
        guard let oldURLString, let oldURL = URL(string: oldURLString), let newURL else {
            return false
        }
        return oldURL.host?.lowercased() != newURL.host?.lowercased()
            || oldURL.path != newURL.path
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == WebSnifferScripts.handlerName,
              let body = message.body as? [String: Any],
              let urlString = body["url"] as? String,
              let url = URL(string: urlString)
        else {
            return
        }

        let mimeType = (body["mimeType"] as? String) ?? ""
        let source = (body["source"] as? String) ?? "unknown"
        let pageURL = (body["pageURL"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let msgMediaTitle = (body["mediaTitle"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let msgPageTitle = (body["pageTitle"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let controllerPageTitle = self.pageTitle.isEmpty ? nil : self.pageTitle
        let resolvedPageTitle = message.frameInfo.isMainFrame
            ? (msgPageTitle ?? controllerPageTitle)
            : (controllerPageTitle ?? msgPageTitle)

        recordMedia(
            url: url,
            mimeType: mimeType,
            source: source,
            pageURL: pageURL,
            mediaTitle: msgMediaTitle,
            pageTitle: resolvedPageTitle
        )
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if isAdBlockEnabled,
           navigationAction.targetFrame?.isMainFrame == true,
           let host = navigationAction.request.url?.host,
           WebAdBlockerRules.isBlockedAdHost(host) {
            decisionHandler(.cancel)
            return
        }
        if navigationAction.targetFrame?.isMainFrame == true,
           let current = webView.url,
           navigationAction.request.url != current {
            initiatingPageURL = current.absoluteString
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        if isDifferentPage(oldURLString: lastCommittedMainURL, newURL: webView.url) {
            clearDetectedMedia()
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if let url = webView.url, url.absoluteString != "about:blank" {
            lastCommittedMainURL = url.absoluteString
            currentPageURL = url.absoluteString
            addressText = url.absoluteString
        }
        if userAgent == nil {
            Task { @MainActor [weak self] in
                _ = await self?.fetchUserAgentIfNeeded()
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        pageTitle = webView.title ?? ""
        backfillMissingPageTitleIfNeeded(pageTitle)
        if let url = webView.url, url.absoluteString != "about:blank" {
            currentPageURL = url.absoluteString
            addressText = url.absoluteString
            historyStore.recordVisit(title: pageTitle, url: url.absoluteString)
        }
        rescanPageMedia()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Swift.Error) {
        isLoading = false
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Swift.Error) {
        isLoading = false
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        let http = navigationResponse.response as? HTTPURLResponse
        let disposition = (http?.value(forHTTPHeaderField: "Content-Disposition") ?? "").lowercased()
        let isAttachment = disposition.contains("attachment")
        let mimeType = navigationResponse.response.mimeType ?? ""
        let lowerMime = mimeType.lowercased()
        let isMediaMime = lowerMime.hasPrefix("video/") || lowerMime.contains("mpegurl")

        if let url = navigationResponse.response.url,
           (!navigationResponse.canShowMIMEType || isAttachment || (navigationResponse.isForMainFrame && isMediaMime)) {
            recordMedia(
                url: url,
                mimeType: mimeType,
                source: "navigation",
                pageURL: initiatingPageURL ?? currentPageURL,
                suggestedName: navigationResponse.response.suggestedFilename,
                pageTitle: self.pageTitle.isEmpty ? nil : self.pageTitle
            )
            if !navigationResponse.canShowMIMEType || isAttachment {
                shouldOpenMediaSheet = true
                decisionHandler(.cancel)
                return
            }
        }

        decisionHandler(.allow)
    }

    // MARK: - WKUIDelegate

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard navigationAction.targetFrame == nil else {
            return nil
        }

        if isAdBlockEnabled {
            guard let targetURL = navigationAction.request.url,
                  let scheme = targetURL.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let targetHost = targetURL.host,
                  !targetHost.isEmpty,
                  !WebAdBlockerRules.isBlockedAdHost(targetHost),
                  !WebAdBlockerRules.isSuspiciousPopunderURL(targetURL)
            else {
                return nil
            }

            let sameSite = WebAdBlockerRules.isSameSite(webView.url?.host, targetHost)
            let isDirectUserClick = (navigationAction.navigationType == .linkActivated)
            if sameSite || isDirectUserClick {
                webView.load(navigationAction.request)
            }
            return nil
        }

        webView.load(navigationAction.request)
        return nil
    }
}

private struct WebViewRepresentable: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

private struct WebBrowserTabView: View {
    @EnvironmentObject private var webController: WebBrowserController
    @EnvironmentObject private var httpManager: MultiThreadDownloadManager
    @EnvironmentObject private var hlsManager: HLSDownloadManager
    @EnvironmentObject private var remoteService: RemoteServerService
    @EnvironmentObject private var draftStore: DownloaderDraftStore

    @AppStorage("webAdBlockEnabled") private var webAdBlockEnabled: Bool = true

    @Binding var selectedTab: TeleGrabTab
    @Binding var showColabQueue: Bool

    @State private var showMediaSheet: Bool = false
    @State private var showHistorySheet: Bool = false
    @State private var previewingMedia: SniffedMediaItem?
    @State private var colabAlertTitle: String = ""
    @State private var colabAlertMessage: String?
    @State private var colabAlertShowsSettingsAction: Bool = false
    @FocusState private var isAddressFocused: Bool

    private var isSecureURL: Bool {
        webController.addressText.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .hasPrefix("https://")
    }

    var body: some View {
        VStack(spacing: 0) {
            browserTopBar

            if webController.isLoading {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(TeleGrabTheme.borderSubtle)
                        Rectangle()
                            .fill(TeleGrabTheme.accentBlue)
                            .frame(width: geometry.size.width * min(1, max(0.05, webController.estimatedProgress)))
                            .animation(.easeOut(duration: 0.15), value: webController.estimatedProgress)
                    }
                }
                .frame(height: 2.5)
            } else {
                Rectangle()
                    .fill(TeleGrabTheme.borderSubtle)
                    .frame(height: 1)
            }

            ZStack(alignment: .bottomTrailing) {
                if webController.hasLoadedPage {
                    WebViewRepresentable(webView: webController.webView)
                        .ignoresSafeArea(edges: [])
                } else {
                    browserStartView
                }

                if !webController.detectedMedia.isEmpty {
                    mediaBadgeButton
                        .padding(.trailing, TeleGrabTheme.spaceLG)
                        .padding(.bottom, TeleGrabTheme.spaceLG)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.easeOut(duration: 0.2), value: webController.detectedMedia.count)
        }
        .background(TeleGrabTheme.background)
        .onAppear {
            webController.prepareUserscriptsOnWebTabStart()
        }
        .onChange(of: webController.shouldOpenMediaSheet) { shouldOpen in
            if shouldOpen {
                showMediaSheet = true
                webController.shouldOpenMediaSheet = false
            }
        }
        .alert(
            colabAlertTitle.isEmpty ? "Colab Server" : colabAlertTitle,
            isPresented: Binding(
                get: { colabAlertMessage != nil },
                set: { isPresented in
                    if !isPresented {
                        colabAlertMessage = nil
                    }
                }
            )
        ) {
            if colabAlertShowsSettingsAction {
                Button("Open Settings") {
                    colabAlertMessage = nil
                    selectedTab = .settings
                }
                Button("Cancel", role: .cancel) {
                    colabAlertMessage = nil
                }
            } else {
                Button("OK", role: .cancel) {
                    colabAlertMessage = nil
                }
            }
        } message: {
            SwiftUI.Text(colabAlertMessage ?? "")
        }
        .sheet(isPresented: $showMediaSheet) {
            SniffedMediaSheet(
                onPreview: { item in
                    showMediaSheet = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        previewingMedia = item
                    }
                },
                onDownloadDirect: { item, customFileName in
                    showMediaSheet = false
                    startDirectDownload(for: item, customFileName: customFileName)
                },
                onDownloadHLS: { item, manualKeyURL, customFileName in
                    showMediaSheet = false
                    startHLSDownload(for: item, manualKeyURL: manualKeyURL, customFileName: customFileName)
                },
                onSendToColab: { item, customFileName in
                    showMediaSheet = false
                    sendMediaToColab(item: item, customFileName: customFileName)
                }
            )
            .environmentObject(webController)
            .environmentObject(httpManager)
            .environmentObject(hlsManager)
            .environmentObject(remoteService)
            .environmentObject(draftStore)
        }
        .sheet(isPresented: $showHistorySheet) {
            WebHistorySheet(historyStore: webController.historyStore) { selectedURL in
                isAddressFocused = false
                webController.loadAddress(selectedURL)
            }
        }
        .fullScreenCover(item: $previewingMedia) { item in
            RemoteMediaPlayerSheet(
                item: item,
                onDownloadDirect: { directItem in
                    previewingMedia = nil
                    startDirectDownload(for: directItem, customFileName: directItem.fileName)
                },
                onDownloadHLS: { hlsItem in
                    previewingMedia = nil
                    startHLSDownload(for: hlsItem, manualKeyURL: "", customFileName: hlsItem.fileName)
                }
            )
            .environmentObject(webController)
            .environmentObject(draftStore)
        }
    }

    private var browserTopBar: some View {
        HStack(spacing: TeleGrabTheme.spaceXS + 2) {
            browserNavButton(symbol: "chevron.left", isEnabled: webController.canGoBack, label: "Back") {
                webController.goBack()
            }

            browserNavButton(symbol: "chevron.right", isEnabled: webController.canGoForward, label: "Forward") {
                webController.goForward()
            }

            HStack(spacing: TeleGrabTheme.spaceSM) {
                Image(systemName: isSecureURL ? "lock.fill" : "globe")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(isSecureURL ? TeleGrabTheme.statusGreen : TeleGrabTheme.textTertiary)

                TextField(
                    "",
                    text: $webController.addressText,
                    prompt: SwiftUI.Text("Search or enter website URL")
                        .foregroundColor(TeleGrabTheme.textTertiary)
                )
                .font(.system(size: 14, weight: .regular))
                .foregroundColor(TeleGrabTheme.textPrimary)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .focused($isAddressFocused)
                .onSubmit {
                    submitAddress()
                }

                if isAddressFocused && !webController.addressText.isEmpty {
                    Button {
                        webController.addressText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(TeleGrabTheme.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear address")
                }

                Button {
                    if webController.hasLoadedPage {
                        webController.reloadOrStop()
                    } else {
                        submitAddress()
                    }
                } label: {
                    Image(systemName: webController.isLoading ? "xmark" : "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(TeleGrabTheme.textSecondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(webController.isLoading ? "Stop loading" : "Reload page")
            }
            .padding(.horizontal, TeleGrabTheme.spaceMD)
            .frame(minHeight: 40)
            .background(
                RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                    .fill(TeleGrabTheme.surfaceInput)
                    .overlay(
                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                            .stroke(
                                isAddressFocused ? TeleGrabTheme.accentBlue : TeleGrabTheme.borderSubtle,
                                lineWidth: 1
                            )
                    )
            )

            historyButton
            adBlockToggleButton
        }
        .padding(.horizontal, TeleGrabTheme.spaceMD)
        .padding(.top, TeleGrabTheme.spaceMD)
        .padding(.bottom, TeleGrabTheme.spaceSM)
        .background(TeleGrabTheme.background)
    }

    private var historyButton: some View {
        Button {
            isAddressFocused = false
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            showHistorySheet = true
        } label: {
            Image(systemName: "clock")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(TeleGrabTheme.textSecondary)
                .frame(width: 34, height: 40)
                .background(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                        .fill(TeleGrabTheme.surfaceCard)
                        .overlay(
                            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                                .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                        )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Browsing history")
    }

    private var adBlockToggleButton: some View {
        Button {
            let nextState = !webAdBlockEnabled
            webAdBlockEnabled = nextState
            webController.setAdBlockEnabled(nextState, reloadIfLoaded: true)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            Image(systemName: webAdBlockEnabled ? "shield.fill" : "shield.slash")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(webAdBlockEnabled ? TeleGrabTheme.accentBlue : TeleGrabTheme.textSecondary)
                .frame(width: 34, height: 40)
                .background(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                        .fill(webAdBlockEnabled ? TeleGrabTheme.accentBlueTint : TeleGrabTheme.surfaceCard)
                        .overlay(
                            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                                .stroke(
                                    webAdBlockEnabled ? TeleGrabTheme.accentBlue.opacity(0.45) : TeleGrabTheme.borderSubtle,
                                    lineWidth: 1
                                )
                        )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(webAdBlockEnabled ? "Disable ad blocker" : "Enable ad blocker")
    }

    private func browserNavButton(
        symbol: String,
        isEnabled: Bool,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(isEnabled ? TeleGrabTheme.textPrimary : TeleGrabTheme.textTertiary)
                .frame(width: 32, height: 40)
                .background(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                        .fill(TeleGrabTheme.surfaceCard)
                        .overlay(
                            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                                .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                        )
                )
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(label)
    }

    private var browserStartView: some View {
        ScrollView {
            VStack(spacing: TeleGrabTheme.spaceXL) {
                VStack(spacing: TeleGrabTheme.spaceMD) {
                    ZStack {
                        Circle()
                            .fill(TeleGrabTheme.accentBlueTint)
                            .frame(width: 64, height: 64)
                        Image(systemName: "globe")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundColor(TeleGrabTheme.accentBlue)
                    }

                    SwiftUI.Text("Web Media Sniffer")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundColor(TeleGrabTheme.textPrimary)

                    SwiftUI.Text("Browse any page to automatically detect HTML5 videos (.mp4, .mov, .m4v, .webm, .mkv) and HLS streams (.m3u8). Direct files use the 16-thread HTTP engine; HLS streams download and auto-remux to MP4.")
                        .font(.system(size: 14, weight: .regular))
                        .foregroundColor(TeleGrabTheme.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .padding(TeleGrabTheme.spaceXL)
                .frame(maxWidth: .infinity)
                .groupedCardStyle()

                VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSM) {
                    SwiftUI.Text("QUICK LAUNCH")
                        .font(.system(size: 12, weight: .medium))
                        .tracking(0.6)
                        .foregroundColor(TeleGrabTheme.textSecondary)
                        .padding(.horizontal, TeleGrabTheme.spaceXS)

                    HStack(spacing: TeleGrabTheme.spaceSM) {
                        quickLinkChip(title: "Google", url: "https://www.google.com")
                        quickLinkChip(title: "DuckDuckGo", url: "https://duckduckgo.com")
                        quickLinkChip(title: "Vimeo", url: "https://vimeo.com")
                    }
                }
            }
            .padding(TeleGrabTheme.spaceLG)
            .padding(.top, TeleGrabTheme.spaceXL)
        }
        .background(TeleGrabTheme.background)
        .scrollDismissesKeyboard(.interactively)
    }

    private func quickLinkChip(title: String, url: String) -> some View {
        Button {
            isAddressFocused = false
            webController.loadAddress(url)
        } label: {
            SwiftUI.Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(TeleGrabTheme.accentBlue)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 40)
                .background(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                        .fill(TeleGrabTheme.accentBlueTint)
                        .overlay(
                            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                                .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                        )
                )
        }
        .buttonStyle(.plain)
    }

    private var mediaBadgeButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            showMediaSheet = true
        } label: {
            HStack(spacing: TeleGrabTheme.spaceSM) {
                Image(systemName: "film.stack")
                    .font(.system(size: 15, weight: .semibold))
                SwiftUI.Text("Media Found (\(webController.detectedMedia.count))")
                    .font(.system(size: 14, weight: .semibold))
                    .monospacedDigit()
            }
            .foregroundColor(.white)
            .padding(.horizontal, TeleGrabTheme.spaceLG)
            .padding(.vertical, TeleGrabTheme.spaceMD)
            .background(
                Capsule()
                    .fill(TeleGrabTheme.primaryBlue)
                    .overlay(
                        Capsule()
                            .stroke(TeleGrabTheme.accentBlue.opacity(0.65), lineWidth: 1)
                    )
            )
            .shadow(color: Color.black.opacity(0.45), radius: 10, y: 4)
        }
        .buttonStyle(.plain)
    }

    private func submitAddress() {
        isAddressFocused = false
        webController.loadAddress(webController.addressText)
    }

    private func startDirectDownload(for item: SniffedMediaItem, customFileName: String) {
        selectedTab = .downloader
        Task {
            let headers = await webController.buildRequestHeaders(for: item)
            await httpManager.startDownload(
                from: item.url,
                customFileName: customFileName,
                requestHeaders: headers
            )
        }
    }

    private func startHLSDownload(for item: SniffedMediaItem, manualKeyURL: String, customFileName: String) {
        selectedTab = .downloader
        Task {
            let headers = await webController.buildRequestHeaders(for: item)
            await hlsManager.startDownload(
                from: item.url,
                customFileName: customFileName,
                requestHeaders: headers,
                manualKeyURLString: manualKeyURL
            )
        }
    }

    private func sendMediaToColab(item: SniffedMediaItem, customFileName: String) {
        guard remoteService.hasConfiguredServer else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                colabAlertTitle = "Colab Server Not Configured"
                colabAlertMessage = RemoteServerError.missingServerURL.localizedDescription
                colabAlertShowsSettingsAction = true
            }
            return
        }

        Task { @MainActor in
            let headers = await webController.buildRequestHeaders(for: item)
            let referer = headers["Referer"] ?? item.referer ?? webController.currentPageURL
            let userAgent = headers["User-Agent"] ?? item.userAgent ?? webController.userAgent

            draftStore.rememberCapturedMetadata(
                url: item.url.absoluteString,
                filename: customFileName,
                referer: referer,
                userAgent: userAgent
            )

            do {
                _ = try await remoteService.sendDownload(
                    url: item.url.absoluteString,
                    filename: customFileName,
                    mode: remoteService.selectedMode.rawValue,
                    quality: remoteService.selectedQuality.rawValue,
                    referer: referer,
                    userAgent: userAgent
                )
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    showColabQueue = true
                }
            } catch is CancellationError {
                return
            } catch let remoteError as RemoteServerError {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    colabAlertTitle = "Send to Colab Failed"
                    colabAlertMessage = remoteError.localizedDescription
                    colabAlertShowsSettingsAction = remoteError.suggestsOpeningSettings
                }
            } catch {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    colabAlertTitle = "Send to Colab Failed"
                    colabAlertMessage = error.localizedDescription
                    colabAlertShowsSettingsAction = false
                }
            }
        }
    }
}

private struct SniffedMediaSheet: View {
    @EnvironmentObject private var webController: WebBrowserController
    @EnvironmentObject private var draftStore: DownloaderDraftStore
    @Environment(\.dismiss) private var dismiss

    let onPreview: (SniffedMediaItem) -> Void
    let onDownloadDirect: (SniffedMediaItem, String) -> Void
    let onDownloadHLS: (SniffedMediaItem, String, String) -> Void
    let onSendToColab: (SniffedMediaItem, String) -> Void

    @State private var manualAESKeyURL: String = ""
    @State private var editedFileNames: [String: String] = [:]

    private var hasHLSItems: Bool {
        webController.detectedMedia.contains { $0.kind.isHLS }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: TeleGrabTheme.spaceSM) {
                SwiftUI.Text("Detected Media (\(webController.detectedMedia.count))")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(TeleGrabTheme.textPrimary)

                Spacer()

                Button {
                    webController.rescanPageMedia()
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                } label: {
                    SwiftUI.Text("Rescan")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(TeleGrabTheme.accentBlue)
                }
                .buttonStyle(.plain)

                if !webController.detectedMedia.isEmpty {
                    Button {
                        editedFileNames.removeAll()
                        webController.clearDetectedMedia()
                    } label: {
                        SwiftUI.Text("Clear")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(TeleGrabTheme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, TeleGrabTheme.spaceXS)
                }

                Button("Done") {
                    dismiss()
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(TeleGrabTheme.iosAccentBlue)
                .padding(.leading, TeleGrabTheme.spaceSM)
            }
            .padding(.horizontal, TeleGrabTheme.spaceLG)
            .padding(.vertical, TeleGrabTheme.spaceMD)
            .background(TeleGrabTheme.tabBar)

            Rectangle()
                .fill(TeleGrabTheme.borderSubtle)
                .frame(height: 1)

            ScrollView {
                VStack(spacing: TeleGrabTheme.spaceMD) {
                    if hasHLSItems {
                        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceXS) {
                            SwiftUI.Text("OPTIONAL HLS AES-128 KEY OVERRIDE")
                                .font(.system(size: 11, weight: .medium))
                                .tracking(0.5)
                                .foregroundColor(TeleGrabTheme.textSecondary)
                                .padding(.horizontal, TeleGrabTheme.spaceXS)

                            TextField(
                                "",
                                text: $manualAESKeyURL,
                                prompt: SwiftUI.Text("Custom AES-128 key URL (optional)")
                                    .foregroundColor(TeleGrabTheme.textTertiary)
                            )
                            .font(.system(size: 13, weight: .regular, design: .monospaced))
                            .foregroundColor(TeleGrabTheme.textPrimary)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .frame(minHeight: 40)
                            .padding(.horizontal, TeleGrabTheme.spaceMD)
                            .background(
                                RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                                    .fill(TeleGrabTheme.surfaceInput)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                                            .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                                    )
                            )
                        }
                    }

                    if webController.detectedMedia.isEmpty {
                        EmptyStateCard(text: "No media URLs detected on this page yet. Start playing a video, then tap Rescan.")
                    } else {
                        ForEach(webController.detectedMedia) { item in
                            SniffedMediaCard(
                                item: item,
                                editedStem: editableStemBinding(for: item),
                                onPreview: {
                                    onPreview(item)
                                },
                                onDownload: { resolvedName in
                                    if item.kind.isHLS {
                                        onDownloadHLS(item, manualAESKeyURL, resolvedName)
                                    } else {
                                        onDownloadDirect(item, resolvedName)
                                    }
                                },
                                onSendToColab: { resolvedName in
                                    onSendToColab(item, resolvedName)
                                }
                            )
                        }
                    }
                }
                .padding(TeleGrabTheme.spaceLG)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(TeleGrabTheme.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private func editableStemBinding(for item: SniffedMediaItem) -> Binding<String> {
        Binding(
            get: {
                editedFileNames[item.id] ?? item.defaultEditableStem
            },
            set: { newValue in
                editedFileNames[item.id] = TeleGrabFormatters.stripInvalidFileNameCharacters(newValue)
            }
        )
    }
}

private struct SniffedMediaCard: View {
    @EnvironmentObject private var webController: WebBrowserController
    @EnvironmentObject private var draftStore: DownloaderDraftStore

    let item: SniffedMediaItem
    @Binding var editedStem: String
    let onPreview: () -> Void
    let onDownload: (String) -> Void
    let onSendToColab: (String) -> Void

    @State private var isCopied: Bool = false
    @State private var copyResetTask: Task<Void, Never>?

    private var requiredExtension: String {
        item.preferredDownloadExtension
    }

    private var resolvedFileName: String {
        TeleGrabFormatters.resolvedDownloadFileName(
            customInput: editedStem,
            defaultFileName: item.fileName,
            requiredExtension: requiredExtension
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceMD) {
            HStack(spacing: TeleGrabTheme.spaceXS + 2) {
                SwiftUI.Text(item.kind.rawValue)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(item.kind.badgeForeground)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(item.kind.badgeBackground)
                            .overlay(
                                Capsule()
                                    .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                            )
                    )

                SwiftUI.Text(item.sourceLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(TeleGrabTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(TeleGrabTheme.surfaceElevated)
                    )

                Spacer()
            }

            VStack(alignment: .leading, spacing: TeleGrabTheme.spaceXS) {
                if let videoTitle = item.displayTitle {
                    SwiftUI.Text(videoTitle)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(TeleGrabTheme.textPrimary)
                        .lineLimit(2)
                        .truncationMode(.tail)

                    HStack(spacing: 5) {
                        Image(systemName: "doc")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(TeleGrabTheme.accentBlue)
                        SwiftUI.Text(resolvedFileName)
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .foregroundColor(TeleGrabTheme.accentBlue)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                } else {
                    SwiftUI.Text(resolvedFileName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(TeleGrabTheme.textPrimary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }

                SwiftUI.Text(item.url.absoluteString)
                    .font(.system(size: 12, weight: .regular, design: .monospaced))
                    .foregroundColor(TeleGrabTheme.textSecondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }

            HStack(spacing: TeleGrabTheme.spaceSM) {
                Image(systemName: "pencil")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(TeleGrabTheme.textSecondary)

                TextField(
                    "",
                    text: $editedStem,
                    prompt: SwiftUI.Text(item.defaultEditableStem.isEmpty ? "File name" : item.defaultEditableStem)
                        .foregroundColor(TeleGrabTheme.textTertiary)
                )
                .font(.system(size: 13, weight: .regular))
                .foregroundColor(TeleGrabTheme.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onChange(of: editedStem) { newValue in
                    let cleaned = TeleGrabFormatters.stripInvalidFileNameCharacters(newValue)
                    if cleaned != newValue {
                        editedStem = cleaned
                    }
                }

                if !editedStem.isEmpty {
                    Button {
                        editedStem = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(TeleGrabTheme.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear filename")
                }

                SwiftUI.Text(".\(requiredExtension)")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(TeleGrabTheme.accentBlue)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusXS, style: .continuous)
                            .fill(TeleGrabTheme.accentBlueTint)
                    )
                    .fixedSize()
            }
            .padding(.leading, TeleGrabTheme.spaceMD)
            .padding(.trailing, TeleGrabTheme.spaceXS + 2)
            .frame(minHeight: 40)
            .background(
                RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                    .fill(TeleGrabTheme.surfaceInput)
                    .overlay(
                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                            .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                    )
            )

            HStack(spacing: TeleGrabTheme.spaceSM) {
                Button(action: onPreview) {
                    HStack(spacing: TeleGrabTheme.spaceXS) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 12, weight: .semibold))
                        SwiftUI.Text("Preview")
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .foregroundColor(TeleGrabTheme.textPrimary)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 38)
                    .background(
                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                            .fill(TeleGrabTheme.surfaceElevated)
                            .overlay(
                                RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                                    .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                            )
                    )
                }
                .buttonStyle(.plain)

                Button {
                    copyLinkToPasteboard()
                } label: {
                    HStack(spacing: TeleGrabTheme.spaceXS) {
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 12, weight: .semibold))
                        SwiftUI.Text(isCopied ? "Copied!" : "Copy Link")
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .foregroundColor(isCopied ? TeleGrabTheme.statusGreen : TeleGrabTheme.textPrimary)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 38)
                    .background(
                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                            .fill(isCopied ? TeleGrabTheme.statusGreenBg : TeleGrabTheme.surfaceElevated)
                            .overlay(
                                RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                                    .stroke(
                                        isCopied ? TeleGrabTheme.statusGreen.opacity(0.45) : TeleGrabTheme.borderSubtle,
                                        lineWidth: 1
                                    )
                            )
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy detected media URL")

                Button {
                    onDownload(resolvedFileName)
                } label: {
                    HStack(spacing: TeleGrabTheme.spaceXS) {
                        Image(systemName: "arrow.down.to.line")
                            .font(.system(size: 12, weight: .semibold))
                        SwiftUI.Text("Download")
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 38)
                    .background(
                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                            .fill(TeleGrabTheme.primaryBlue)
                    )
                }
                .buttonStyle(.plain)
            }

            Button {
                onSendToColab(resolvedFileName)
            } label: {
                HStack(spacing: TeleGrabTheme.spaceXS + 2) {
                    Image(systemName: "icloud.and.arrow.up")
                        .font(.system(size: 13, weight: .semibold))
                    SwiftUI.Text("Send to Colab")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundColor(TeleGrabTheme.accentBlue)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 38)
                .background(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                        .fill(TeleGrabTheme.accentBlueTint)
                        .overlay(
                            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                                .stroke(TeleGrabTheme.accentBlue.opacity(0.45), lineWidth: 1)
                        )
                )
            }
            .buttonStyle(.plain)
        }
        .padding(TeleGrabTheme.spaceLG)
        .groupedCardStyle()
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private func copyLinkToPasteboard() {
        UIPasteboard.general.string = item.url.absoluteString
        draftStore.rememberCapturedMetadata(
            url: item.url.absoluteString,
            filename: resolvedFileName,
            referer: item.referer ?? webController.currentPageURL,
            userAgent: item.userAgent ?? webController.userAgent
        )
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        copyResetTask?.cancel()
        withAnimation(.easeInOut(duration: 0.15)) {
            isCopied = true
        }
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                isCopied = false
            }
            copyResetTask = nil
        }
    }
}

private struct RemoteMediaPlayerSheet: View {
    @EnvironmentObject private var webController: WebBrowserController
    @EnvironmentObject private var draftStore: DownloaderDraftStore
    @Environment(\.dismiss) private var dismiss

    let item: SniffedMediaItem
    let onDownloadDirect: (SniffedMediaItem) -> Void
    let onDownloadHLS: (SniffedMediaItem) -> Void

    @State private var player: AVPlayer?
    @State private var isLoadingAsset: Bool = true
    @State private var copiedNotice: Bool = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: TeleGrabTheme.spaceMD) {
                Button("Done") {
                    dismiss()
                }
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(TeleGrabTheme.iosAccentBlue)

                Spacer()

                SwiftUI.Text(item.displayTitle ?? item.fileName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(TeleGrabTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                HStack(spacing: TeleGrabTheme.spaceMD) {
                    Button {
                        copyLinkToPasteboard()
                    } label: {
                        Image(systemName: copiedNotice ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(copiedNotice ? TeleGrabTheme.statusGreen : TeleGrabTheme.textSecondary)
                    }
                    .accessibilityLabel("Copy detected media URL")

                    if item.kind.isHLS {
                        Button {
                            onDownloadHLS(item)
                        } label: {
                            Image(systemName: "arrow.down.to.line")
                                .font(.system(size: 17, weight: .medium))
                                .foregroundColor(TeleGrabTheme.iosAccentBlue)
                        }
                        .accessibilityLabel("Download HLS stream")
                    } else {
                        Button {
                            onDownloadDirect(item)
                        } label: {
                            Image(systemName: "arrow.down.to.line")
                                .font(.system(size: 17, weight: .medium))
                                .foregroundColor(TeleGrabTheme.iosAccentBlue)
                        }
                        .accessibilityLabel("Download file")
                    }
                }
            }
            .padding(.horizontal, TeleGrabTheme.spaceLG)
            .padding(.vertical, TeleGrabTheme.spaceMD)
            .background(TeleGrabTheme.tabBar)

            if item.kind.isAVPlayerSupported {
                ZStack {
                    VideoPlayer(player: player)
                        .ignoresSafeArea(edges: .bottom)

                    if isLoadingAsset {
                        ProgressView()
                            .tint(TeleGrabTheme.accentBlue)
                    }
                }
            } else {
                VStack(spacing: TeleGrabTheme.spaceLG) {
                    Image(systemName: "film")
                        .font(.system(size: 40))
                        .foregroundColor(TeleGrabTheme.textSecondary)

                    SwiftUI.Text("\(item.kind.rawValue) preview isn't natively supported by iOS AVPlayer.")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(TeleGrabTheme.textSecondary)
                        .multilineTextAlignment(.center)

                    PrimaryActionButton(title: "Download File", isLoading: false) {
                        onDownloadDirect(item)
                    }
                    .frame(maxWidth: 240)
                }
                .padding(TeleGrabTheme.spaceXL)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(TeleGrabTheme.background.ignoresSafeArea())
        .task(id: item.id) {
            guard item.kind.isAVPlayerSupported else {
                isLoadingAsset = false
                return
            }
            let headers = await webController.buildRequestHeaders(for: item)
            let options: [String: Any]? = headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers]
            let asset = AVURLAsset(url: item.url, options: options)
            let playerItem = AVPlayerItem(asset: asset)
            BackgroundKeepAliveManager.shared.suspendForMediaPlayback(true)
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
            let avPlayer = AVPlayer(playerItem: playerItem)
            self.player = avPlayer
            self.isLoadingAsset = false
            avPlayer.play()
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
            player?.pause()
            player = nil
            BackgroundKeepAliveManager.shared.suspendForMediaPlayback(false)
        }
    }

    private func copyLinkToPasteboard() {
        UIPasteboard.general.string = item.url.absoluteString
        draftStore.rememberCapturedMetadata(
            url: item.url.absoluteString,
            filename: item.fileName,
            referer: item.referer ?? webController.currentPageURL,
            userAgent: item.userAgent ?? webController.userAgent
        )
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        copyResetTask?.cancel()
        withAnimation(.easeInOut(duration: 0.15)) {
            copiedNotice = true
        }
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                copiedNotice = false
            }
            copyResetTask = nil
        }
    }
}

// MARK: - Preview

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
            .environmentObject(TeleGrabManager())
            .environmentObject(MultiThreadDownloadManager.shared)
            .environmentObject(HLSDownloadManager.shared)
            .environmentObject(WebBrowserController())
            .environmentObject(DownloaderDraftStore())
            .environmentObject(RemoteServerService.shared)
            .preferredColorScheme(.dark)
    }
}
