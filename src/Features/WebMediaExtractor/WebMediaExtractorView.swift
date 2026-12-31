//
//  WebMediaExtractorView.swift
//  TeleGrab
//
//  Standalone dark-mode SwiftUI UI for the Wrath-style Web Media Extractor module.
//  Uses TeleGrabTheme tokens without modifying any existing view or navigation file.
//
//  Usage example:
//      .sheet(isPresented: $showExtractor) {
//          WebMediaExtractorView(initialURL: currentURL, showsDismissButton: true)
//      }
//

import SwiftUI
import UIKit

struct WebMediaExtractorView: View {
    @ObservedObject private var service: WebMediaExtractorService
    @Environment(\.dismiss) private var dismiss

    @State private var urlInput: String
    @State private var refererInput: String
    @State private var userAgentInput: String
    @State private var cookiesInput: String
    @State private var showHeadersEditor: Bool = false
    @State private var selectedFilter: WebMediaFormatFilter = .all
    @State private var copiedToastMessage: String?
    @State private var colabStatusMessage: String?
    @State private var sendingFormatID: String?
    @State private var colabErrorMessage: String?
    @State private var didAttachCallback: Bool = false

    @FocusState private var focusedField: InputField?

    private let showsDismissButton: Bool
    private let onFileSaved: ((URL) -> Void)?

    private enum InputField: Hashable {
        case url
        case referer
        case userAgent
        case cookies
    }

    @MainActor
    init(
        service: WebMediaExtractorService? = nil,
        initialURL: String = "",
        initialReferer: String = "",
        initialUserAgent: String = "",
        initialCookies: String = "",
        showsDismissButton: Bool = false,
        onFileSaved: ((URL) -> Void)? = nil
    ) {
        self._service = ObservedObject(wrappedValue: service ?? .shared)
        self._urlInput = State(initialValue: initialURL)
        self._refererInput = State(initialValue: initialReferer)
        self._userAgentInput = State(initialValue: initialUserAgent)
        self._cookiesInput = State(initialValue: initialCookies)
        self.showsDismissButton = showsDismissButton
        self.onFileSaved = onFileSaved
    }

    private var hasCustomHeaders: Bool {
        !refererInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !userAgentInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !cookiesInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var availableFilters: [WebMediaFormatFilter] {
        guard let result = service.lastResult else { return [.all] }
        let matched = WebMediaFormatFilter.allCases.filter { filter in
            filter == .all || result.formats.contains(where: { filter.matches($0) })
        }
        return matched.count > 2 ? matched : [.all]
    }

    private var filteredFormats: [WebMediaFormat] {
        guard let result = service.lastResult else { return [] }
        return result.formats.filter { selectedFilter.matches($0) }
    }

    private var hasTerminalDownloads: Bool {
        service.downloads.contains { $0.phase.isTerminal }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Rectangle()
                .fill(TeleGrabTheme.borderSubtle)
                .frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: TeleGrabTheme.spaceLG) {
                    inputCard

                    if let toast = copiedToastMessage {
                        statusToast(text: toast, tint: TeleGrabTheme.statusGreen, bg: TeleGrabTheme.statusGreenBg, icon: "checkmark.circle.fill")
                    }

                    if let colabMsg = colabStatusMessage {
                        statusToast(text: colabMsg, tint: TeleGrabTheme.accentBlue, bg: TeleGrabTheme.accentBlueTint, icon: "icloud.and.arrow.up")
                    }

                    if let colabErr = colabErrorMessage {
                        errorBanner(message: colabErr) {
                            colabErrorMessage = nil
                        }
                    }

                    if !service.downloads.isEmpty {
                        downloadsSection
                    }

                    if let result = service.lastResult {
                        resultSection(result)
                    } else if !service.isExtracting {
                        emptyStateCard
                    }
                }
                .padding(.horizontal, TeleGrabTheme.spaceLG)
                .padding(.vertical, TeleGrabTheme.spaceLG)
                .padding(.bottom, TeleGrabTheme.spaceXL)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(TeleGrabTheme.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear {
            if !didAttachCallback {
                didAttachCallback = true
                if let onFileSaved {
                    let previousCallback = service.onFileSaved
                    service.onFileSaved = { savedURL in
                        previousCallback?(savedURL)
                        onFileSaved(savedURL)
                    }
                }
            }
            if hasCustomHeaders {
                showHeadersEditor = true
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: TeleGrabTheme.spaceSM) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Web Media Extractor")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(TeleGrabTheme.textPrimary)

                HStack(spacing: TeleGrabTheme.spaceXS + 2) {
                    Circle()
                        .fill(service.isColabServerConfigured ? TeleGrabTheme.statusGreen : TeleGrabTheme.statusAmber)
                        .frame(width: 7, height: 7)

                    Text(service.isColabServerConfigured ? "Colab: \(service.colabServerHost)" : "Native Fallback")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(TeleGrabTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: TeleGrabTheme.spaceXS)

            if showsDismissButton {
                Button("Đóng") {
                    dismiss()
                }
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(TeleGrabTheme.iosAccentBlue)
                .padding(.leading, TeleGrabTheme.spaceXS)
            }
        }
        .padding(.horizontal, TeleGrabTheme.spaceLG)
        .padding(.vertical, TeleGrabTheme.spaceMD)
        .background(TeleGrabTheme.tabBar)
    }

    // MARK: - Input & Analyze Card

    private var inputCard: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceMD) {
            // URL Input Field
            HStack(spacing: TeleGrabTheme.spaceSM) {
                Image(systemName: "link")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(TeleGrabTheme.textTertiary)

                TextField(
                    "",
                    text: $urlInput,
                    prompt: Text("Dán link trang web, .mp4, .m3u8, .mpd...")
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
                    triggerAnalyze()
                }

                if !urlInput.isEmpty {
                    Button {
                        urlInput = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundColor(TeleGrabTheme.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Xoá link")
                }

                Button {
                    pasteURLFromClipboard()
                } label: {
                    Text("Dán")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(TeleGrabTheme.accentBlue)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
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
                            .stroke(focusedField == .url ? TeleGrabTheme.accentBlue : TeleGrabTheme.borderSubtle, lineWidth: 1)
                    )
            )

            // Mode Picker
            VStack(alignment: .leading, spacing: TeleGrabTheme.spaceXS + 2) {
                Text("CHẾ ĐỘ TRÍCH XUẤT")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.5)
                    .foregroundColor(TeleGrabTheme.textSecondary)

                Picker("Chế độ trích xuất", selection: $service.extractionMode) {
                    ForEach(WebMediaExtractionMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            // Optional Headers Disclosure Panel
            DisclosureGroup(isExpanded: $showHeadersEditor) {
                VStack(spacing: TeleGrabTheme.spaceSM) {
                    headerInputField(
                        title: "Referer",
                        placeholder: "https://example.com/",
                        text: $refererInput,
                        field: .referer
                    )

                    headerInputField(
                        title: "User-Agent",
                        placeholder: "Mozilla/5.0 ... (để trống dùng mặc định)",
                        text: $userAgentInput,
                        field: .userAgent
                    )

                    headerInputField(
                        title: "Cookies",
                        placeholder: "session=...; token=...",
                        text: $cookiesInput,
                        field: .cookies
                    )
                }
                .padding(.top, TeleGrabTheme.spaceSM)
            } label: {
                HStack(spacing: TeleGrabTheme.spaceSM) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(TeleGrabTheme.accentBlue)

                    Text("Tuỳ chọn Headers (Referer, User-Agent, Cookies)")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(TeleGrabTheme.textSecondary)

                    if hasCustomHeaders {
                        Text("Đã đặt")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundColor(TeleGrabTheme.statusGreen)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule()
                                    .fill(TeleGrabTheme.statusGreenBg)
                            )
                    }
                }
            }
            .tint(TeleGrabTheme.textSecondary)

            // Primary Analyze Button
            Button {
                triggerAnalyze()
            } label: {
                HStack(spacing: TeleGrabTheme.spaceSM) {
                    if service.isExtracting {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(0.9)
                    } else {
                        Image(systemName: "sparkle.magnifyingglass")
                            .font(.system(size: 15, weight: .semibold))
                    }

                    Text(service.isExtracting ? "Đang phân tích..." : "Phân tích")
                        .font(.system(size: 15, weight: .semibold))
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 46)
                .background(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                        .fill(TeleGrabTheme.primaryBlue)
                )
            }
            .buttonStyle(.plain)
            .disabled(service.isExtracting || urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .opacity(service.isExtracting || urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.65 : 1.0)

            if let err = service.extractionError {
                errorBanner(message: err) {
                    service.extractionError = nil
                }
            }

            if let notice = service.lastResult?.fallbackNotice, !notice.isEmpty {
                noticeBanner(message: notice)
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

    private func headerInputField(
        title: String,
        placeholder: String,
        text: Binding<String>,
        field: InputField
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundColor(TeleGrabTheme.textTertiary)

            HStack(spacing: TeleGrabTheme.spaceXS) {
                TextField(
                    "",
                    text: text,
                    prompt: Text(placeholder)
                        .foregroundColor(TeleGrabTheme.textTertiary)
                )
                .font(.system(size: 13, weight: .regular, design: .monospaced))
                .foregroundColor(TeleGrabTheme.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .focused($focusedField, equals: field)
                .onSubmit {
                    focusedField = nil
                }

                if !text.wrappedValue.isEmpty {
                    Button {
                        text.wrappedValue = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(TeleGrabTheme.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, TeleGrabTheme.spaceSM + 2)
            .frame(minHeight: 38)
            .background(
                RoundedRectangle(cornerRadius: TeleGrabTheme.radiusXS, style: .continuous)
                    .fill(TeleGrabTheme.surfaceInput)
                    .overlay(
                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusXS, style: .continuous)
                            .stroke(focusedField == field ? TeleGrabTheme.accentBlue : TeleGrabTheme.borderSubtle, lineWidth: 1)
                    )
            )
        }
    }

    // MARK: - Independent Download Progress Section

    private var downloadsSection: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSM) {
            HStack {
                Text("Tiến trình tải (\(service.downloads.count))")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(TeleGrabTheme.textPrimary)

                Spacer()

                if hasTerminalDownloads {
                    Button("Xoá đã xong") {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        service.clearCompletedDownloads()
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(TeleGrabTheme.accentBlue)
                    .buttonStyle(.plain)
                }
            }

            ForEach(service.downloads) { item in
                WebMediaDownloadTaskCard(
                    item: item,
                    onCancel: {
                        service.cancelDownload(id: item.id)
                    },
                    onRetry: {
                        service.retryDownload(id: item.id)
                    },
                    onRemove: {
                        service.removeDownload(id: item.id)
                    }
                )
            }
        }
    }

    // MARK: - Extracted Media Result & Formats

    private func resultSection(_ result: WebMediaExtractionResult) -> some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceMD) {
            resultSummaryCard(result)

            if availableFilters.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: TeleGrabTheme.spaceSM) {
                        ForEach(availableFilters) { filter in
                            let isSelected = selectedFilter == filter
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                selectedFilter = filter
                            } label: {
                                Text(filter.displayName)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(isSelected ? .white : TeleGrabTheme.textSecondary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(
                                        Capsule()
                                            .fill(isSelected ? TeleGrabTheme.primaryBlue : TeleGrabTheme.surfaceCard)
                                            .overlay(
                                                Capsule()
                                                    .stroke(isSelected ? TeleGrabTheme.primaryBlue : TeleGrabTheme.borderSubtle, lineWidth: 1)
                                            )
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            HStack {
                Text("Danh sách format (\(filteredFormats.count))")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(TeleGrabTheme.textPrimary)

                Spacer()
            }

            if filteredFormats.isEmpty {
                Text("Không có format nào thuộc bộ lọc \"\(selectedFilter.displayName)\".")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundColor(TeleGrabTheme.textTertiary)
                    .padding(TeleGrabTheme.spaceLG)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                            .fill(TeleGrabTheme.surfaceCard)
                            .overlay(
                                RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                                    .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                            )
                    )
            } else {
                ForEach(filteredFormats) { format in
                    let activeItem = service.activeDownload(forFormatID: format.id)
                    WebMediaFormatCard(
                        format: format,
                        activeDownload: activeItem,
                        isColabConfigured: service.isColabServerConfigured,
                        isSendingToColab: sendingFormatID == format.id,
                        onDownload: {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            service.startDownload(for: format, suggestedTitle: result.title)
                        },
                        onCopyURL: {
                            UIPasteboard.general.string = format.url.absoluteString
                            UINotificationFeedbackGenerator().notificationOccurred(.success)
                            showTemporaryToast("Đã sao chép link gốc")
                        },
                        onSendToColab: {
                            sendFormatToColab(format, title: result.title)
                        }
                    )
                }
            }
        }
    }

    private func resultSummaryCard(_ result: WebMediaExtractionResult) -> some View {
        HStack(alignment: .top, spacing: TeleGrabTheme.spaceMD) {
            if let thumbnailURL = result.thumbnailURL {
                AsyncImage(url: thumbnailURL) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFill()
                    case .failure:
                        thumbnailPlaceholder
                    case .empty:
                        ZStack {
                            TeleGrabTheme.surfaceElevated
                            ProgressView()
                                .tint(TeleGrabTheme.accentBlue)
                                .scaleEffect(0.75)
                        }
                    @unknown default:
                        thumbnailPlaceholder
                    }
                }
                .frame(width: 84, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                        .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                )
            } else {
                thumbnailPlaceholder
                    .frame(width: 60, height: 60)
                    .clipShape(RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous))
            }

            VStack(alignment: .leading, spacing: TeleGrabTheme.spaceXS + 2) {
                Text(result.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(TeleGrabTheme.textPrimary)
                    .lineLimit(2)

                HStack(spacing: TeleGrabTheme.spaceXS + 2) {
                    if let uploader = result.uploader, !uploader.isEmpty {
                        Text(uploader)
                            .font(.system(size: 12, weight: .regular))
                            .foregroundColor(TeleGrabTheme.textSecondary)
                            .lineLimit(1)
                    }
                    if let duration = result.formattedDuration {
                        Text("· \(duration)")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundColor(TeleGrabTheme.textSecondary)
                    }
                }

                HStack(spacing: TeleGrabTheme.spaceXS + 2) {
                    HStack(spacing: 4) {
                        Image(systemName: result.engine.systemImageName)
                            .font(.system(size: 10, weight: .semibold))
                        Text(result.engine.displayName)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    }
                    .foregroundColor(TeleGrabTheme.accentBlue)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(TeleGrabTheme.accentBlueTint)
                    )

                    if let extractorName = result.extractorName,
                       !extractorName.isEmpty,
                       extractorName.lowercased() != result.engine.displayName.lowercased() {
                        Text(extractorName)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundColor(TeleGrabTheme.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Capsule()
                                    .fill(TeleGrabTheme.surfaceElevated)
                            )
                            .lineLimit(1)
                    }

                    Text("\(result.formats.count) format")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(TeleGrabTheme.textTertiary)
                }
            }

            Spacer(minLength: 0)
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
    }

    private var thumbnailPlaceholder: some View {
        ZStack {
            TeleGrabTheme.surfaceElevated
            Image(systemName: "play.rectangle.fill")
                .font(.system(size: 20, weight: .medium))
                .foregroundColor(TeleGrabTheme.textTertiary)
        }
    }

    // MARK: - Banners & Empty State

    private var emptyStateCard: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSM) {
            HStack(spacing: TeleGrabTheme.spaceSM) {
                Image(systemName: "waveform.and.magnifyingglass")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(TeleGrabTheme.accentBlue)

                Text("Bắt & tải media từ link web")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(TeleGrabTheme.textPrimary)
            }

            Text("Dán URL bất kỳ và nhấn \"Phân tích\". Chế độ Tự động sẽ ưu tiên Colab Server (yt-dlp / gallery-dl) nếu đã cấu hình, và tự động fallback sang Generic Native Parser (HTML, JSON-LD, .mp4, .m3u8, .mpd) khi offline hoặc chưa hỗ trợ.")
                .font(.system(size: 13, weight: .regular))
                .foregroundColor(TeleGrabTheme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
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

    private func errorBanner(message: String, onDismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: TeleGrabTheme.spaceSM) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(TeleGrabTheme.destructive)
                .padding(.top, 2)

            Text(message)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(TeleGrabTheme.destructive)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(TeleGrabTheme.textTertiary)
            }
            .buttonStyle(.plain)
        }
        .padding(TeleGrabTheme.spaceMD)
        .background(
            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                .fill(TeleGrabTheme.destructiveBg)
                .overlay(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                        .stroke(TeleGrabTheme.destructive.opacity(0.35), lineWidth: 1)
                )
        )
    }

    private func noticeBanner(message: String) -> some View {
        HStack(alignment: .top, spacing: TeleGrabTheme.spaceSM) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(TeleGrabTheme.statusAmber)
                .padding(.top, 1)

            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(TeleGrabTheme.statusAmber)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .padding(TeleGrabTheme.spaceMD)
        .background(
            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                .fill(TeleGrabTheme.statusAmberBg)
                .overlay(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                        .stroke(TeleGrabTheme.statusAmber.opacity(0.35), lineWidth: 1)
                )
        )
    }

    private func statusToast(text: String, tint: Color, bg: Color, icon: String) -> some View {
        HStack(spacing: TeleGrabTheme.spaceSM) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(tint)
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(tint)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, TeleGrabTheme.spaceMD)
        .padding(.vertical, TeleGrabTheme.spaceSM + 2)
        .background(
            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                .fill(bg)
                .overlay(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                        .stroke(tint.opacity(0.3), lineWidth: 1)
                )
        )
    }

    // MARK: - Actions

    private func pasteURLFromClipboard() {
        if let pasted = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
           !pasted.isEmpty {
            urlInput = pasted
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private func triggerAnalyze() {
        focusedField = nil
        colabErrorMessage = nil
        colabStatusMessage = nil
        selectedFilter = .all
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        Task {
            await service.extract(
                url: urlInput,
                referer: refererInput,
                userAgent: userAgentInput,
                cookies: cookiesInput,
                mode: service.extractionMode
            )
        }
    }

    private func sendFormatToColab(_ format: WebMediaFormat, title: String) {
        guard sendingFormatID == nil else { return }
        sendingFormatID = format.id
        colabErrorMessage = nil
        colabStatusMessage = nil
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        Task {
            defer { sendingFormatID = nil }
            do {
                let jobID = try await service.sendToColab(format: format, suggestedTitle: title)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                colabStatusMessage = "Đã gửi tới Colab Queue (Job: \(jobID))"
            } catch {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                colabErrorMessage = error.localizedDescription
            }
        }
    }

    private func showTemporaryToast(_ message: String) {
        copiedToastMessage = message
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if copiedToastMessage == message {
                copiedToastMessage = nil
            }
        }
    }
}

// MARK: - Format Card

private struct WebMediaFormatCard: View {
    let format: WebMediaFormat
    let activeDownload: WebMediaDownloadTaskItem?
    let isColabConfigured: Bool
    let isSendingToColab: Bool
    let onDownload: () -> Void
    let onCopyURL: () -> Void
    let onSendToColab: () -> Void

    private var kindTint: Color {
        switch format.kind {
        case .videoWithAudio:
            return TeleGrabTheme.accentBlue
        case .videoOnly:
            return TeleGrabTheme.statusAmber
        case .audioOnly:
            return TeleGrabTheme.statusGreen
        case .hlsStream:
            return TeleGrabTheme.iosAccentBlue
        case .dashManifest:
            return TeleGrabTheme.statusAmber
        case .galleryImage:
            return TeleGrabTheme.textSecondary
        }
    }

    private var metadataLine: String {
        var parts: [String] = []
        if let res = format.resolutionText {
            parts.append(res)
        }
        if let fps = format.fpsText {
            parts.append(fps)
        }
        if let bitrate = format.bitrateText {
            parts.append(bitrate)
        }
        if let size = format.filesizeText {
            parts.append(size)
        }
        if let codecs = format.codecSummary {
            parts.append(codecs)
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSM + 2) {
            // Top Pills
            HStack(spacing: TeleGrabTheme.spaceXS + 2) {
                HStack(spacing: 4) {
                    Image(systemName: format.kind.systemImageName)
                        .font(.system(size: 10, weight: .semibold))
                    Text(format.kind.displayLabel)
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundColor(kindTint)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(kindTint.opacity(0.16))
                )

                Text(format.normalizedExtension.uppercased())
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(TeleGrabTheme.textPrimary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(TeleGrabTheme.surfaceElevated)
                    )

                Spacer(minLength: 4)

                if let sizeText = format.filesizeText {
                    Text(sizeText)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundColor(TeleGrabTheme.textPrimary)
                } else {
                    Text("Chưa rõ dung lượng")
                        .font(.system(size: 11, weight: .regular))
                        .foregroundColor(TeleGrabTheme.textTertiary)
                }
            }

            // Quality Label & Details
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: TeleGrabTheme.spaceSM) {
                    Text(format.qualityLabel)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(TeleGrabTheme.textPrimary)

                    if let note = format.formatNote,
                       !note.isEmpty,
                       note.caseInsensitiveCompare(format.qualityLabel) != .orderedSame {
                        Text(note)
                            .font(.system(size: 12, weight: .regular))
                            .foregroundColor(TeleGrabTheme.textSecondary)
                            .lineLimit(1)
                    }
                }

                if !metadataLine.isEmpty {
                    Text(metadataLine)
                        .font(.system(size: 12, weight: .regular, design: .monospaced))
                        .foregroundColor(TeleGrabTheme.textSecondary)
                        .lineLimit(2)
                }

                Text(format.url.absoluteString)
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundColor(TeleGrabTheme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            // Inline Active Download Progress Hint
            if let activeDownload {
                HStack(spacing: TeleGrabTheme.spaceSM) {
                    ProgressView(value: activeDownload.clampedProgress)
                        .tint(TeleGrabTheme.accentBlue)
                    Text(activeDownload.percentText)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundColor(TeleGrabTheme.accentBlue)
                }
            }

            // Action Buttons
            HStack(spacing: TeleGrabTheme.spaceSM) {
                Button {
                    onDownload()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: activeDownload != nil ? "arrow.down.circle.fill" : "arrow.down.to.line")
                            .font(.system(size: 13, weight: .semibold))
                        Text(downloadButtonLabel)
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 38)
                    .background(
                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusSM, style: .continuous)
                            .fill(format.isDirectNativeDownloadable ? TeleGrabTheme.primaryBlue : TeleGrabTheme.surfaceElevated)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!format.isDirectNativeDownloadable || activeDownload != nil)
                .opacity(format.isDirectNativeDownloadable ? (activeDownload != nil ? 0.75 : 1.0) : 0.6)

                if isColabConfigured {
                    Button {
                        onSendToColab()
                    } label: {
                        HStack(spacing: 4) {
                            if isSendingToColab {
                                ProgressView()
                                    .tint(TeleGrabTheme.accentBlue)
                                    .scaleEffect(0.75)
                            } else {
                                Image(systemName: "icloud.and.arrow.up")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            Text("Colab")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundColor(TeleGrabTheme.accentBlue)
                        .padding(.horizontal, 12)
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
                    .disabled(isSendingToColab)
                }

                Button {
                    onCopyURL()
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(TeleGrabTheme.textSecondary)
                        .frame(width: 38, height: 38)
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
                .accessibilityLabel("Sao chép link format")
            }

            if !format.isDirectNativeDownloadable {
                Text("Luồng DASH (.mpd) phân đoạn cần Colab Server (yt-dlp/ffmpeg) để tải và ghép audio + video.")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundColor(TeleGrabTheme.statusAmber)
            }
        }
        .padding(TeleGrabTheme.spaceMD)
        .background(
            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                .fill(TeleGrabTheme.surfaceCard)
                .overlay(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                        .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                )
        )
    }

    private var downloadButtonLabel: String {
        if !format.isDirectNativeDownloadable {
            return "Cần Colab Server"
        }
        if let activeDownload {
            return "Đang tải \(activeDownload.percentText)"
        }
        return "Tải về"
    }
}

// MARK: - Download Task Progress Card

private struct WebMediaDownloadTaskCard: View {
    let item: WebMediaDownloadTaskItem
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onRemove: () -> Void

    private var accentColor: Color {
        switch item.phase {
        case .preparing, .downloading:
            return TeleGrabTheme.accentBlue
        case .merging:
            return TeleGrabTheme.statusAmber
        case .completed:
            return TeleGrabTheme.statusGreen
        case .failed:
            return TeleGrabTheme.destructive
        case .cancelled:
            return TeleGrabTheme.textSecondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSM) {
            HStack(spacing: TeleGrabTheme.spaceXS + 2) {
                Text(item.phase.statusLabel)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(accentColor.opacity(0.16))
                    )

                Text(item.format.normalizedExtension.uppercased())
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(TeleGrabTheme.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(TeleGrabTheme.surfaceElevated)
                    )

                Spacer(minLength: 4)

                if item.speedBytesPerSecond > 0 && item.phase.isActive {
                    Text(TeleGrabFormatters.formatSpeed(item.speedBytesPerSecond))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundColor(TeleGrabTheme.textSecondary)
                }

                Text(item.percentText)
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundColor(accentColor)
            }

            Text(item.fileName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(TeleGrabTheme.textPrimary)
                .lineLimit(2)
                .truncationMode(.middle)

            // Independent Progress Bar
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(TeleGrabTheme.surfaceElevated)
                        .frame(height: 8)

                    Capsule()
                        .fill(accentColor)
                        .frame(
                            width: item.clampedProgress > 0 ? max(8, geometry.size.width * item.clampedProgress) : 0,
                            height: 8
                        )
                        .animation(.easeOut(duration: 0.2), value: item.clampedProgress)
                }
            }
            .frame(height: 8)

            HStack(spacing: TeleGrabTheme.spaceSM) {
                Text(item.statusDetail)
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundColor(isFailed ? TeleGrabTheme.destructive : TeleGrabTheme.textSecondary)
                    .lineLimit(2)

                Spacer(minLength: 4)

                if item.phase.isActive {
                    Button("Huỷ") {
                        onCancel()
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(TeleGrabTheme.destructive)
                    .buttonStyle(.plain)
                } else if let savedURL = item.savedFileURL {
                    ShareLink(item: savedURL) {
                        HStack(spacing: 4) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 12, weight: .semibold))
                            Text("Chia sẻ")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundColor(TeleGrabTheme.accentBlue)
                    }

                    Button {
                        onRemove()
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(TeleGrabTheme.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, 6)
                } else {
                    Button("Thử lại") {
                        onRetry()
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(TeleGrabTheme.accentBlue)
                    .buttonStyle(.plain)

                    Button("Xoá") {
                        onRemove()
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(TeleGrabTheme.textTertiary)
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(TeleGrabTheme.spaceMD)
        .background(
            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                .fill(TeleGrabTheme.surfaceCard)
                .overlay(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                        .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                )
        )
    }

    private var isFailed: Bool {
        if case .failed = item.phase { return true }
        return false
    }
}
