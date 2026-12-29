//
//  ColabQueueSheet.swift
//  TeleGrab
//
//  Modal sheet displaying remote Colab download queue with 3s battery-safe polling.
//

import SwiftUI
import UIKit

struct ColabQueueSheet: View {
    @EnvironmentObject private var remoteService: RemoteServerService
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var jobs: [RemoteJob] = []
    @State private var isInitialLoading: Bool = true
    @State private var isRefreshing: Bool = false
    @State private var isClearing: Bool = false
    @State private var pollingErrorMessage: String?
    @State private var alertTitle: String = ""
    @State private var alertMessage: String?
    @State private var hasShownInitialErrorAlert: Bool = false
    @State private var lastUpdatedAt: Date?

    private static let pollIntervalNanoseconds: UInt64 = 3_000_000_000

    private var hasCompletedJobs: Bool {
        jobs.contains { $0.normalizedStatus == .done || $0.normalizedStatus == .error }
    }

    private var subtitleText: String {
        if let lastUpdatedAt {
            let formatted = Self.timeFormatter.string(from: lastUpdatedAt)
            return "\(remoteService.displayHost) · Updated \(formatted)"
        }
        return "\(remoteService.displayHost) · Auto-refresh 3s"
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Rectangle()
                .fill(TeleGrabTheme.borderSubtle)
                .frame(height: 1)

            ScrollView {
                VStack(spacing: TeleGrabTheme.spaceMD) {
                    if let pollingErrorMessage {
                        errorBanner(message: pollingErrorMessage)
                    }

                    if isInitialLoading && jobs.isEmpty {
                        loadingCard
                    } else if jobs.isEmpty {
                        emptyStateCard
                    } else {
                        ForEach(jobs) { job in
                            ColabJobCard(job: job)
                        }
                    }
                }
                .padding(TeleGrabTheme.spaceLG)
            }
        }
        .background(TeleGrabTheme.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                await pollStatus(showAlertOnError: !hasShownInitialErrorAlert)
                do {
                    try await Task.sleep(nanoseconds: Self.pollIntervalNanoseconds)
                } catch {
                    break
                }
            }
        }
        .alert(
            alertTitle.isEmpty ? "Colab Queue" : alertTitle,
            isPresented: Binding(
                get: { alertMessage != nil },
                set: { isPresented in
                    if !isPresented {
                        alertMessage = nil
                    }
                }
            )
        ) {
            Button("OK", role: .cancel) {
                alertMessage = nil
            }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private var headerBar: some View {
        HStack(spacing: TeleGrabTheme.spaceSM) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: TeleGrabTheme.spaceXS + 2) {
                    Text("Colab Queue")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundColor(TeleGrabTheme.textPrimary)

                    Text("(\(jobs.count))")
                        .font(.system(size: 15, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundColor(TeleGrabTheme.textSecondary)
                }

                Text(subtitleText)
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundColor(TeleGrabTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: TeleGrabTheme.spaceXS)

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                Task {
                    await pollStatus(showAlertOnError: true)
                }
            } label: {
                Group {
                    if isRefreshing {
                        ProgressView()
                            .tint(TeleGrabTheme.accentBlue)
                            .scaleEffect(0.8)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(TeleGrabTheme.accentBlue)
                    }
                }
                .frame(width: 32, height: 32)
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
            .disabled(isRefreshing || isClearing)
            .accessibilityLabel("Refresh Colab Queue")

            Button {
                clearDoneTapped()
            } label: {
                HStack(spacing: 4) {
                    if isClearing {
                        ProgressView()
                            .tint(TeleGrabTheme.textPrimary)
                            .scaleEffect(0.75)
                    }
                    Text("Clear Done")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundColor(hasCompletedJobs ? TeleGrabTheme.accentBlue : TeleGrabTheme.textSecondary)
                .padding(.horizontal, 10)
                .frame(minHeight: 32)
                .background(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusXS, style: .continuous)
                        .fill(hasCompletedJobs ? TeleGrabTheme.accentBlueTint : TeleGrabTheme.surfaceElevated)
                        .overlay(
                            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusXS, style: .continuous)
                                .stroke(
                                    hasCompletedJobs ? TeleGrabTheme.accentBlue.opacity(0.45) : TeleGrabTheme.borderSubtle,
                                    lineWidth: 1
                                )
                        )
                )
            }
            .buttonStyle(.plain)
            .disabled(isClearing || !remoteService.hasConfiguredServer)
            .opacity(isClearing ? 0.7 : 1.0)

            Button("Done") {
                dismiss()
            }
            .font(.system(size: 15, weight: .semibold))
            .foregroundColor(TeleGrabTheme.iosAccentBlue)
            .padding(.leading, TeleGrabTheme.spaceXS)
        }
        .padding(.horizontal, TeleGrabTheme.spaceLG)
        .padding(.vertical, TeleGrabTheme.spaceMD)
        .background(TeleGrabTheme.tabBar)
    }

    private func errorBanner(message: String) -> some View {
        HStack(alignment: .top, spacing: TeleGrabTheme.spaceSM) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(TeleGrabTheme.destructive)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: TeleGrabTheme.spaceXS) {
                Text(message)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(TeleGrabTheme.destructive)
                    .fixedSize(horizontal: false, vertical: true)

                Button("Retry") {
                    Task {
                        await pollStatus(showAlertOnError: true)
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(TeleGrabTheme.accentBlue)
                .buttonStyle(.plain)
            }

            Spacer(minLength: 4)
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

    private var loadingCard: some View {
        HStack(spacing: TeleGrabTheme.spaceMD) {
            ProgressView()
                .tint(TeleGrabTheme.accentBlue)
            Text("Connecting to Colab server...")
                .font(.system(size: 14, weight: .regular))
                .foregroundColor(TeleGrabTheme.textSecondary)
            Spacer()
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

    private var emptyStateCard: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSM) {
            HStack(spacing: TeleGrabTheme.spaceSM) {
                Image(systemName: "tray")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(TeleGrabTheme.textSecondary)
                Text("No remote jobs")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(TeleGrabTheme.textPrimary)
            }

            Text("No jobs in Colab queue yet. Use Send to Colab on the Downloader tab to queue a remote download.")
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

    @MainActor
    private func pollStatus(showAlertOnError: Bool) async {
        guard !Task.isCancelled else { return }
        if !isInitialLoading {
            isRefreshing = true
        }
        defer {
            isInitialLoading = false
            isRefreshing = false
        }

        do {
            let fetchedJobs = try await remoteService.fetchStatus()
            guard !Task.isCancelled else { return }
            jobs = fetchedJobs
            pollingErrorMessage = nil
            lastUpdatedAt = Date()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            let message = error.localizedDescription
            pollingErrorMessage = message
            if showAlertOnError {
                hasShownInitialErrorAlert = true
                alertTitle = "Cannot Load Queue"
                alertMessage = message
            }
        }
    }

    private func clearDoneTapped() {
        guard !isClearing else { return }
        isClearing = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        Task { @MainActor in
            defer { isClearing = false }
            do {
                try await remoteService.clearCompleted()
                await pollStatus(showAlertOnError: false)
            } catch is CancellationError {
                return
            } catch {
                alertTitle = "Clear Done Failed"
                alertMessage = error.localizedDescription
            }
        }
    }
}

private struct ColabJobCard: View {
    let job: RemoteJob

    private var statusColor: Color {
        switch job.normalizedStatus {
        case .queued:
            return TeleGrabTheme.statusAmber
        case .downloading:
            return TeleGrabTheme.accentBlue
        case .done:
            return TeleGrabTheme.statusGreen
        case .error:
            return TeleGrabTheme.destructive
        case .unknown:
            return TeleGrabTheme.textSecondary
        }
    }

    private var statusBackground: Color {
        switch job.normalizedStatus {
        case .queued:
            return TeleGrabTheme.statusAmberBg
        case .downloading:
            return TeleGrabTheme.accentBlueTint
        case .done:
            return TeleGrabTheme.statusGreenBg
        case .error:
            return TeleGrabTheme.destructiveBg
        case .unknown:
            return TeleGrabTheme.surfaceElevated
        }
    }

    private var trimmedSpeed: String {
        job.speed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var showSubtitleURL: Bool {
        let trimmedURL = job.url.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmedURL.isEmpty && trimmedURL != job.displayFilename
    }

    var body: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceMD) {
            HStack(spacing: TeleGrabTheme.spaceXS + 2) {
                Text(job.normalizedStatus.badgeTitle)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(statusColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(statusBackground)
                            .overlay(
                                Capsule()
                                    .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                            )
                    )
                    .fixedSize()

                Text("\(job.mode.uppercased()) · \(job.quality)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(TeleGrabTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(TeleGrabTheme.surfaceElevated)
                    )
                    .fixedSize()

                Spacer(minLength: TeleGrabTheme.spaceXS)

                if !trimmedSpeed.isEmpty {
                    Text(trimmedSpeed)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundColor(TeleGrabTheme.textSecondary)
                        .lineLimit(1)
                }
            }

            VStack(alignment: .leading, spacing: TeleGrabTheme.spaceXS) {
                Text(job.displayFilename)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(TeleGrabTheme.textPrimary)
                    .lineLimit(2)
                    .truncationMode(.middle)

                if showSubtitleURL {
                    Text(job.url)
                        .font(.system(size: 11, weight: .regular, design: .monospaced))
                        .foregroundColor(TeleGrabTheme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            HStack(spacing: TeleGrabTheme.spaceMD) {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(TeleGrabTheme.surfaceElevated)
                            .frame(height: 8)

                        Capsule()
                            .fill(statusColor)
                            .frame(
                                width: max(job.normalizedProgress > 0 ? 8 : 0, geometry.size.width * job.normalizedProgress),
                                height: 8
                            )
                            .animation(.easeOut(duration: 0.2), value: job.normalizedProgress)
                    }
                }
                .frame(height: 8)

                Text(job.percentText)
                    .font(.system(size: 13, weight: .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundColor(statusColor)
                    .fixedSize()
            }

            if !job.latestLogLine.isEmpty {
                Text(job.latestLogLine)
                    .font(.system(size: 12, weight: .regular, design: .monospaced))
                    .foregroundColor(job.normalizedStatus == .error ? TeleGrabTheme.destructive : TeleGrabTheme.textSecondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, TeleGrabTheme.spaceSM + 2)
                    .padding(.vertical, TeleGrabTheme.spaceSM)
                    .background(
                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusXS, style: .continuous)
                            .fill(TeleGrabTheme.surfaceInput)
                            .overlay(
                                RoundedRectangle(cornerRadius: TeleGrabTheme.radiusXS, style: .continuous)
                                    .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                            )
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
}
