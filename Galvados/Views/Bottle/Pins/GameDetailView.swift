//
//  GameDetailView.swift
//  Whisky
//
//  This file is part of Whisky.
//
//  Whisky is free software: you can redistribute it and/or modify it under the terms
//  of the GNU General Public License as published by the Free Software Foundation,
//  either version 3 of the License, or (at your option) any later version.
//
//  Whisky is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
//  without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
//  See the GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License along with Whisky.
//  If not, see https://www.gnu.org/licenses/.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers
import GalvadosKit

/// 精简版游戏详情页：展示封面海报、开发商、发售日、评分、标签及游戏简介
struct GameDetailView: View {
    @ObservedObject var bottle: Bottle
    @ObservedObject private var program: Program
    let entry: PinnedEntry
    @Binding var path: NavigationPath
    let allBottles: [Bottle]

    @Environment(\.dismiss) private var dismiss
    @State private var showEditSheet = false
    @State private var showRemoveConfirm = false
    @State private var localCoverImage: NSImage?
    @State private var peIcon: Image?

    init(
        bottle: Bottle,
        entry: PinnedEntry,
        path: Binding<NavigationPath>,
        allBottles: [Bottle]
    ) {
        self.bottle = bottle
        self.entry = entry
        self._path = path
        self.allBottles = allBottles
        self._program = ObservedObject(wrappedValue: entry.program)
    }

    private var currentPin: PinnedProgram {
        bottle.settings.pins.first(where: { $0.url == entry.program.url }) ?? entry.pin
    }

    var body: some View {
        let pin = currentPin
        let meta = pin.metadata
        let candidateCoverURL = bottle.localCoverCandidateURL(for: pin)
        let displayedLocalImage = candidateCoverURL.flatMap { CoverImageCache.cachedImage(for: $0) }
            ?? (candidateCoverURL != nil ? localCoverImage : nil)

        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                headerSection(pin: pin, meta: meta, localImage: displayedLocalImage)
                Divider()
                summarySection(meta: meta)
            }
            .padding(24)
        }
        .navigationTitle(pin.name)
        .sheet(isPresented: $showEditSheet) {
            PinCreationView(
                bottle: bottle,
                allBottles: allBottles,
                editingEntry: PinnedEntry(bottle: bottle, pin: pin, program: entry.program)
            )
        }
        .confirmationDialog("library.remove.confirmTitle", isPresented: $showRemoveConfirm) {
            Button("button.unpin", role: .destructive) {
                entry.program.pinned = false
                Task { await bottle.refreshProgramsInBackground(includeStartMenu: false) }
                dismiss()
            }
            Button("create.cancel", role: .cancel) {}
        } message: {
            Text("library.remove.confirmMessage")
        }
        .task(id: candidateCoverURL) {
            guard let candidateCoverURL else {
                localCoverImage = nil
                return
            }
            let loaded = await CoverImageCache.loadImage(for: candidateCoverURL)
            guard !Task.isCancelled else { return }
            localCoverImage = loaded
        }
    }

    private func headerSection(pin: PinnedProgram, meta: GameMetadata?, localImage: NSImage?) -> some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(spacing: 10) {
                Color.clear
                    .frame(width: 210, height: 280)
                    .overlay {
                        coverPoster(localImage: localImage, meta: meta)
                    }
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .contentShape(RoundedRectangle(cornerRadius: 14))
                    .shadow(color: .black.opacity(0.22), radius: 10, y: 5)

                Button("detail.changeCover") {
                    chooseLocalCover(for: pin)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            }

            VStack(alignment: .leading, spacing: 16) {
                titleBlock(pin: pin, meta: meta)
                actionButtonsRow
                metadataGrid(meta: meta)
                tagsBlock(meta: meta)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func titleBlock(pin: PinnedProgram, meta: GameMetadata?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(pin.name)
                .font(.largeTitle.bold())
                .textSelection(.enabled)

            if let original = meta?.originalName,
               !original.isEmpty,
               original != pin.name {
                Text(original)
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private var actionButtonsRow: some View {
        HStack(spacing: 10) {
            Button {
                entry.program.run()
            } label: {
                if program.isLaunching {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("button.run")
                    }
                } else {
                    Label("button.run", systemImage: "play.fill")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(program.isLaunching)

            Button {
                path.append(entry.program)
            } label: {
                Label("program.config", systemImage: "gearshape")
            }
            .buttonStyle(.bordered)

            Button {
                showEditSheet = true
            } label: {
                Label("library.editMetadata", systemImage: "sparkles")
            }
            .buttonStyle(.bordered)

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([entry.program.url])
            } label: {
                Label("button.showInFinder", systemImage: "folder")
            }
            .buttonStyle(.bordered)

            Button(role: .destructive) {
                showRemoveConfirm = true
            } label: {
                Label("button.unpin", systemImage: "trash")
            }
            .buttonStyle(.bordered)
        }
    }

    private func metadataGrid(meta: GameMetadata?) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 150, maximum: 220), alignment: .leading)],
            alignment: .leading,
            spacing: 12
        ) {
            infoCell(label: "detail.container", value: bottle.settings.name)
            sourceCell(meta: meta)
            infoCell(label: "detail.developer", value: meta?.developer)
            infoCell(label: "detail.releaseDate", value: meta?.releaseDate)
            if let score = meta?.score, score > 0 {
                infoCell(label: "detail.score", value: String(format: "%.2f", score))
            }
        }
    }

    @ViewBuilder
    private func sourceCell(meta: GameMetadata?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("detail.source")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if let meta {
                if let extId = meta.externalId, let extURL = meta.source.externalURL(for: extId) {
                    Link(destination: extURL) {
                        Label(meta.source.displayName, systemImage: "arrow.up.right.square")
                    }
                } else {
                    Text(meta.source.displayName)
                }
            } else {
                Text("-")
            }
        }
    }

    private func infoCell(label: LocalizedStringKey, value: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value?.isEmpty == false ? (value ?? "-") : "-")
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func tagsBlock(meta: GameMetadata?) -> some View {
        if let tags = meta?.tags, !tags.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("detail.tags")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                TagFlowLayout(spacing: 6) {
                    ForEach(tags, id: \.self) { tag in
                        Text(tag)
                            .font(.caption)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                    }
                }
            }
        }
    }

    private func summarySection(meta: GameMetadata?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("detail.summary")
                .font(.title3.bold())

            if let summary = meta?.summary, !summary.isEmpty {
                Text(summary)
                    .font(.body)
                    .lineSpacing(5)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            } else {
                HStack(spacing: 12) {
                    Text("detail.noSummary")
                        .foregroundStyle(.secondary)
                    Button("library.editMetadata") {
                        showEditSheet = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    @ViewBuilder
    private func coverPoster(localImage: NSImage?, meta: GameMetadata?) -> some View {
        if let localImage {
            Image(nsImage: localImage)
                .resizable()
                .scaledToFill()
        } else if let remoteStr = meta?.coverURL, let remoteURL = URL(string: remoteStr) {
            AsyncImage(url: remoteURL) { phase in
                switch phase {
                case let .success(loaded):
                    loaded
                        .resizable()
                        .scaledToFill()
                case .empty:
                    loadingRemoteCover
                default:
                    fallbackCover
                }
            }
        } else {
            fallbackCover
        }
    }

    private var loadingRemoteCover: some View {
        ZStack {
            LinearGradient(
                colors: [Color.accentColor.opacity(0.24), Color.secondary.opacity(0.16)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            ProgressView()
                .controlSize(.regular)
        }
    }

    private var fallbackCover: some View {
        ZStack {
            LinearGradient(
                colors: [Color.accentColor.opacity(0.24), Color.secondary.opacity(0.16)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            if let peIcon {
                peIcon
                    .resizable()
                    .scaledToFit()
                    .frame(width: 84, height: 84)
            } else {
                Image(systemName: "gamecontroller.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(.secondary)
            }
        }
        .task {
            guard peIcon == nil else { return }
            let targetProgram = entry.program
            let loadedIcon = await Task.detached(priority: .utility) { () -> NSImage? in
                guard let peFile = targetProgram.peFile,
                      let image = peFile.bestIcon(),
                      image.isValid else {
                    return nil
                }
                return image
            }.value
            guard !Task.isCancelled else { return }
            if let loadedIcon {
                self.peIcon = Image(nsImage: loadedIcon)
            }
        }
    }

    private func chooseLocalCover(for pin: PinnedProgram) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        panel.begin { result in
            guard result == .OK, let imageURL = panel.urls.first else { return }
            let oldCoverURL = bottle.localCoverCandidateURL(for: pin)
            let baseMeta = pin.metadata ?? GameMetadata(source: .custom)
            let pinName = pin.name
            let targetBottle = bottle
            let programURL = entry.program.url
            Task.detached(priority: .userInitiated) {
                guard let savedFileName = GameMetadataExtractor.cacheLocalCoverImage(
                    from: imageURL,
                    into: targetBottle
                ) else {
                    return
                }
                await MainActor.run {
                    if let oldCoverURL {
                        CoverImageCache.invalidate(for: oldCoverURL)
                    }
                    var updatedMeta = baseMeta
                    updatedMeta.localCoverFileName = savedFileName
                    targetBottle.updatePin(at: programURL, name: pinName, metadata: updatedMeta)
                }
            }
        }
    }
}

/// 自适应换行的标签流式布局
private struct TagFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 600
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > maxWidth, x > 0 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
