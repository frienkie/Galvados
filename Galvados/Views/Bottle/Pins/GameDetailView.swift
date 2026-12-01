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

    private var metadata: GameMetadata? {
        currentPin.metadata
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                headerSection
                Divider()
                summarySection
            }
            .padding(24)
        }
        .navigationTitle(currentPin.name)
        .sheet(isPresented: $showEditSheet) {
            PinCreationView(
                bottle: bottle,
                allBottles: allBottles,
                editingEntry: PinnedEntry(bottle: bottle, pin: currentPin, program: entry.program)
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
        .task {
            let targetProgram = entry.program
            let task = Task.detached(priority: .utility) {
                guard let peFile = targetProgram.peFile,
                      let image = peFile.bestIcon(),
                      image.isValid else {
                    return nil as Image?
                }
                return Image(nsImage: image)
            }
            self.peIcon = await task.value
        }
    }

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(spacing: 10) {
                Color.clear
                    .frame(width: 210, height: 280)
                    .overlay {
                        coverPoster
                    }
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .contentShape(RoundedRectangle(cornerRadius: 14))
                    .shadow(color: .black.opacity(0.22), radius: 10, y: 5)

                Button("detail.changeCover") {
                    chooseLocalCover()
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            }

            VStack(alignment: .leading, spacing: 16) {
                titleBlock
                actionButtonsRow
                metadataGrid
                tagsBlock
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(currentPin.name)
                .font(.largeTitle.bold())
                .textSelection(.enabled)

            if let original = metadata?.originalName,
               !original.isEmpty,
               original != currentPin.name {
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

    private var metadataGrid: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 150, maximum: 220), alignment: .leading)],
            alignment: .leading,
            spacing: 12
        ) {
            infoCell(label: "detail.container", value: bottle.settings.name)
            sourceCell
            infoCell(label: "detail.developer", value: metadata?.developer)
            infoCell(label: "detail.releaseDate", value: metadata?.releaseDate)
            if let score = metadata?.score, score > 0 {
                infoCell(label: "detail.score", value: String(format: "%.2f", score))
            }
        }
    }

    @ViewBuilder
    private var sourceCell: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("detail.source")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if let meta = metadata {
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
    private var tagsBlock: some View {
        if let tags = metadata?.tags, !tags.isEmpty {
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

    private var summarySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("detail.summary")
                .font(.title3.bold())

            if let summary = metadata?.summary, !summary.isEmpty {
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
    private var coverPoster: some View {
        if let localURL = bottle.localCoverURL(for: currentPin),
           let nsImage = CoverImageCache.image(for: localURL) {
            Image(nsImage: nsImage)
                .resizable()
                .scaledToFill()
        } else if let remoteStr = metadata?.coverURL, let remoteURL = URL(string: remoteStr) {
            AsyncImage(url: remoteURL) { phase in
                switch phase {
                case let .success(loaded):
                    loaded
                        .resizable()
                        .scaledToFill()
                default:
                    fallbackCover
                }
            }
        } else {
            fallbackCover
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
    }

    private func chooseLocalCover() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        panel.begin { result in
            guard result == .OK, let imageURL = panel.urls.first else { return }
            guard let savedFileName = GameMetadataExtractor.cacheLocalCoverImage(
                from: imageURL,
                into: bottle
            ) else {
                return
            }
            var updatedMeta = metadata ?? GameMetadata(source: .custom)
            updatedMeta.localCoverFileName = savedFileName
            bottle.updatePin(at: entry.program.url, name: currentPin.name, metadata: updatedMeta)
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
