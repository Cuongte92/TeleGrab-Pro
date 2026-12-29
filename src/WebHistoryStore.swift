//
//  WebHistoryStore.swift
//  TeleGrab
//
//  Persistent browsing history store (Documents/web_history.json) and modal sheet UI.
//

import Foundation
import SwiftUI
import UIKit

// MARK: - History Model

struct WebHistoryItem: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let title: String
    let url: String
    let timestamp: Date

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case url
        case timestamp
    }

    init(
        id: UUID = UUID(),
        title: String,
        url: String,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.url = url
        self.timestamp = timestamp
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.title = (try? container.decodeIfPresent(String.self, forKey: .title)) ?? ""
        self.url = try container.decode(String.self, forKey: .url)
        self.timestamp = (try? container.decodeIfPresent(Date.self, forKey: .timestamp)) ?? Date()
    }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if let host = URL(string: url)?.host, !host.isEmpty {
            return host
        }
        return url
    }

    var displayHost: String {
        if let host = URL(string: url)?.host, !host.isEmpty {
            return host
        }
        return url
    }

    var formattedTimestamp: String {
        Self.timestampFormatter.string(from: timestamp)
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()
}

// MARK: - History Store

@MainActor
final class WebHistoryStore: ObservableObject {
    static let historyFileName = "web_history.json"
    static let maxItems = 200

    @Published private(set) var items: [WebHistoryItem] = []

    private let fileURL: URL
    private let ioQueue = DispatchQueue(label: "com.telegrab.pro.webhistory.io", qos: .utility)

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            self.fileURL = documentsURL.appendingPathComponent(Self.historyFileName)
        }
        loadFromDisk()
    }

    func recordVisit(title: String?, url rawURL: String) {
        let trimmedURL = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty,
              trimmedURL.lowercased() != "about:blank",
              let parsedURL = URL(string: trimmedURL),
              let scheme = parsedURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsedURL.host,
              !host.isEmpty
        else {
            return
        }

        let cleanedTitle = Self.normalizeTitle(title)

        // Prevent consecutive duplicate entries by updating the latest entry in place.
        if let latest = items.first, latest.url == trimmedURL {
            let updatedTitle = cleanedTitle.isEmpty ? latest.title : cleanedTitle
            items[0] = WebHistoryItem(
                id: latest.id,
                title: updatedTitle,
                url: trimmedURL,
                timestamp: Date()
            )
            saveToDisk()
            return
        }

        let entry = WebHistoryItem(
            title: cleanedTitle.isEmpty ? host : cleanedTitle,
            url: trimmedURL,
            timestamp: Date()
        )
        items.insert(entry, at: 0)
        if items.count > Self.maxItems {
            items = Array(items.prefix(Self.maxItems))
        }
        saveToDisk()
    }

    func updateLatestTitleIfMatching(url rawURL: String, title rawTitle: String) {
        let trimmedURL = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedTitle = Self.normalizeTitle(rawTitle)
        guard !trimmedURL.isEmpty,
              !cleanedTitle.isEmpty,
              let latest = items.first,
              latest.url == trimmedURL,
              latest.title != cleanedTitle
        else {
            return
        }

        items[0] = WebHistoryItem(
            id: latest.id,
            title: cleanedTitle,
            url: latest.url,
            timestamp: latest.timestamp
        )
        saveToDisk()
    }

    func delete(id: UUID) {
        let previousCount = items.count
        items.removeAll { $0.id == id }
        if items.count != previousCount {
            saveToDisk()
        }
    }

    func clearAll() {
        guard !items.isEmpty else { return }
        items.removeAll()
        saveToDisk()
    }

    private func loadFromDisk() {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              !data.isEmpty
        else {
            items = []
            return
        }

        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        if let decoded = try? isoDecoder.decode([WebHistoryItem].self, from: data) {
            items = Array(decoded.prefix(Self.maxItems))
            return
        }

        let fallbackDecoder = JSONDecoder()
        if let decoded = try? fallbackDecoder.decode([WebHistoryItem].self, from: data) {
            items = Array(decoded.prefix(Self.maxItems))
        } else {
            items = []
        }
    }

    private func saveToDisk() {
        let snapshot = items
        let destination = fileURL
        ioQueue.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted]
            guard let data = try? encoder.encode(snapshot) else { return }
            let directory = destination.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: destination, options: [.atomic])
        }
    }

    private static func normalizeTitle(_ raw: String?) -> String {
        guard let raw else { return "" }
        return raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - History Sheet UI

struct WebHistorySheet: View {
    @ObservedObject var historyStore: WebHistoryStore
    @Environment(\.dismiss) private var dismiss

    let onSelectURL: (String) -> Void

    @State private var searchText: String = ""
    @State private var showClearConfirmation: Bool = false

    private var filteredItems: [WebHistoryItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return historyStore.items }
        return historyStore.items.filter { item in
            item.title.localizedCaseInsensitiveContains(query)
                || item.url.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Rectangle()
                .fill(TeleGrabTheme.borderSubtle)
                .frame(height: 1)

            searchBar
                .padding(.horizontal, TeleGrabTheme.spaceLG)
                .padding(.vertical, TeleGrabTheme.spaceMD)
                .background(TeleGrabTheme.background)

            if historyStore.items.isEmpty {
                emptyState(
                    icon: "clock",
                    title: "No browsing history",
                    message: "Pages you visit in the Web tab will automatically appear here (up to \(WebHistoryStore.maxItems) recent entries)."
                )
            } else if filteredItems.isEmpty {
                emptyState(
                    icon: "magnifyingglass",
                    title: "No matching history",
                    message: "No saved pages matched \"\(searchText.trimmingCharacters(in: .whitespacesAndNewlines))\"."
                )
            } else {
                List {
                    ForEach(filteredItems) { item in
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            onSelectURL(item.url)
                            dismiss()
                        } label: {
                            WebHistoryRowCard(item: item)
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(TeleGrabTheme.background)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                historyStore.delete(id: item.id)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(TeleGrabTheme.background)
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .background(TeleGrabTheme.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .alert("Clear Browsing History?", isPresented: $showClearConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Clear All", role: .destructive) {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                historyStore.clearAll()
            }
        } message: {
            Text("This permanently deletes all saved pages from Documents/web_history.json.")
        }
    }

    private var headerBar: some View {
        HStack(spacing: TeleGrabTheme.spaceSM) {
            HStack(spacing: TeleGrabTheme.spaceXS + 2) {
                Text("History")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(TeleGrabTheme.textPrimary)

                Text("(\(historyStore.items.count))")
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundColor(TeleGrabTheme.textSecondary)
            }

            Spacer(minLength: TeleGrabTheme.spaceXS)

            Button {
                showClearConfirmation = true
            } label: {
                Text("Clear All")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(historyStore.items.isEmpty ? TeleGrabTheme.textTertiary : TeleGrabTheme.destructive)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 32)
                    .background(
                        RoundedRectangle(cornerRadius: TeleGrabTheme.radiusXS, style: .continuous)
                            .fill(historyStore.items.isEmpty ? TeleGrabTheme.surfaceElevated : TeleGrabTheme.destructiveBg)
                            .overlay(
                                RoundedRectangle(cornerRadius: TeleGrabTheme.radiusXS, style: .continuous)
                                    .stroke(
                                        historyStore.items.isEmpty ? TeleGrabTheme.borderSubtle : TeleGrabTheme.destructive.opacity(0.35),
                                        lineWidth: 1
                                    )
                            )
                    )
            }
            .buttonStyle(.plain)
            .disabled(historyStore.items.isEmpty)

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

    private var searchBar: some View {
        HStack(spacing: TeleGrabTheme.spaceSM) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(TeleGrabTheme.textTertiary)

            TextField(
                "",
                text: $searchText,
                prompt: Text("Search title or URL")
                    .foregroundColor(TeleGrabTheme.textTertiary)
            )
            .font(.system(size: 14, weight: .regular))
            .foregroundColor(TeleGrabTheme.textPrimary)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.search)

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundColor(TeleGrabTheme.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, TeleGrabTheme.spaceMD)
        .frame(minHeight: 42)
        .background(
            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                .fill(TeleGrabTheme.surfaceInput)
                .overlay(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                        .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                )
        )
    }

    private func emptyState(icon: String, title: String, message: String) -> some View {
        VStack {
            VStack(alignment: .leading, spacing: TeleGrabTheme.spaceSM) {
                HStack(spacing: TeleGrabTheme.spaceSM) {
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(TeleGrabTheme.textSecondary)
                    Text(title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(TeleGrabTheme.textPrimary)
                }

                Text(message)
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
            .padding(.horizontal, TeleGrabTheme.spaceLG)
            .padding(.top, TeleGrabTheme.spaceXS)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TeleGrabTheme.background)
    }
}

private struct WebHistoryRowCard: View {
    let item: WebHistoryItem

    var body: some View {
        VStack(alignment: .leading, spacing: TeleGrabTheme.spaceXS + 2) {
            Text(item.displayTitle)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(TeleGrabTheme.textPrimary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)

            Text(item.url)
                .font(.system(size: 12, weight: .regular, design: .monospaced))
                .foregroundColor(TeleGrabTheme.accentBlue)
                .lineLimit(1)
                .truncationMode(.middle)

            HStack(spacing: TeleGrabTheme.spaceSM) {
                Text(item.displayHost)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(TeleGrabTheme.textTertiary)
                    .lineLimit(1)

                Spacer(minLength: TeleGrabTheme.spaceXS)

                Text(item.formattedTimestamp)
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundColor(TeleGrabTheme.textSecondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(TeleGrabTheme.spaceMD)
        .background(
            RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                .fill(TeleGrabTheme.surfaceCard)
                .overlay(
                    RoundedRectangle(cornerRadius: TeleGrabTheme.radiusMD, style: .continuous)
                        .stroke(TeleGrabTheme.borderSubtle, lineWidth: 1)
                )
        )
        .contentShape(Rectangle())
    }
}
