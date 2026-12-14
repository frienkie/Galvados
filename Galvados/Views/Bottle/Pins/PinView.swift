//
//  PinView.swift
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
import GalvadosKit

@MainActor
enum CoverImageCache {
    private static let cache: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 128
        return cache
    }()

    /// 纯内存读取缓存封面，不在视图渲染路径触发磁盘 I/O
    static func cachedImage(for url: URL) -> NSImage? {
        cache.object(forKey: url as NSURL)
    }

    static func invalidate(for url: URL) {
        cache.removeObject(forKey: url as NSURL)
    }

    /// 异步检查并解码本地封面图片后回填内存缓存
    static func loadImage(for url: URL) async -> NSImage? {
        let key = url as NSURL
        if let cached = cache.object(forKey: key) {
            return cached
        }
        let loaded = await Task.detached(priority: .utility) {
            guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
                return nil as NSImage?
            }
            return NSImage(contentsOf: url)
        }.value
        if let loaded {
            cache.setObject(loaded, forKey: key)
        }
        return loaded
    }
}

private struct PinCoverTaskKey: Equatable {
    let localURL: URL?
    let remoteCoverURL: String?
}

struct PinView: View {
    @ObservedObject var bottle: Bottle
    @ObservedObject private var program: Program
    let entry: PinnedEntry
    let showBottleBadge: Bool
    @Binding var path: NavigationPath
    var onEdit: (PinnedEntry) -> Void

    @State private var localCoverImage: NSImage?
    @State private var peIcon: Image?
    @State private var isHovering: Bool = false
    @State private var opening: Bool = false

    init(
        bottle: Bottle,
        entry: PinnedEntry,
        showBottleBadge: Bool,
        path: Binding<NavigationPath>,
        onEdit: @escaping (PinnedEntry) -> Void
    ) {
        self.bottle = bottle
        self.entry = entry
        self.showBottleBadge = showBottleBadge
        self._path = path
        self.onEdit = onEdit
        self._program = ObservedObject(wrappedValue: entry.program)
    }

    private var currentPin: PinnedProgram {
        bottle.settings.pins.first(where: { $0.url == entry.program.url }) ?? entry.pin
    }

    private func subtitleText(metadata: GameMetadata?) -> String {
        if let dev = metadata?.developer, !dev.isEmpty {
            return dev
        }
        if let date = metadata?.releaseDate, !date.isEmpty {
            return date
        }
        return entry.program.name
    }

    var body: some View {
        let pin = currentPin
        let metadata = pin.metadata
        let candidateCoverURL = bottle.localCoverCandidateURL(for: pin)
        let displayedLocalImage = candidateCoverURL.flatMap { CoverImageCache.cachedImage(for: $0) }
            ?? (candidateCoverURL != nil ? localCoverImage : nil)

        VStack(alignment: .leading, spacing: 8) {
            coverPoster(localImage: displayedLocalImage, metadata: metadata)
                .shadow(color: .black.opacity(isHovering ? 0.28 : 0.12), radius: isHovering ? 10 : 4, y: 4)
                .scaleEffect(opening ? 1.08 : (isHovering ? 1.03 : 1.0))
                .opacity(opening ? 0.5 : 1.0)

            VStack(alignment: .center, spacing: 2) {
                Text(pin.name)
                    .font(.headline)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .help(pin.name)

                Text(subtitleText(metadata: metadata))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .animation(.easeOut(duration: 0.16), value: isHovering)
        .onHover { hovering in
            isHovering = hovering
        }
        .onTapGesture {
            path.append(entry)
        }
        .contextMenu {
            Button("button.run", systemImage: "play.fill") {
                runProgram()
            }
            .labelStyle(.titleAndIcon)
            .disabled(program.isLaunching)

            Button("library.viewDetails", systemImage: "info.circle") {
                path.append(entry)
            }
            .labelStyle(.titleAndIcon)

            Button("library.editMetadata", systemImage: "sparkles") {
                onEdit(entry)
            }
            .labelStyle(.titleAndIcon)

            Divider()

            ProgramMenuView(program: entry.program, path: $path)

            Button("button.showInFinder", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([entry.program.url])
            }
            .labelStyle(.titleAndIcon)
        }
        .task(id: PinCoverTaskKey(localURL: candidateCoverURL, remoteCoverURL: metadata?.coverURL)) {
            await loadCoverAndFallbackIcon(localURL: candidateCoverURL, remoteCoverURL: metadata?.coverURL)
        }
    }

    @ViewBuilder
    private func coverPoster(localImage: NSImage?, metadata: GameMetadata?) -> some View {
        Color.clear
            .aspectRatio(3.0 / 4.0, contentMode: .fit)
            .overlay {
                posterBackground(localImage: localImage, metadata: metadata)
            }
            .clipped()
            .overlay {
                posterBadges(metadata: metadata)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.primary.opacity(isHovering ? 0.25 : 0.1), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private func posterBackground(localImage: NSImage?, metadata: GameMetadata?) -> some View {
        if let localImage {
            Image(nsImage: localImage)
                .resizable()
                .scaledToFill()
        } else if let remoteStr = metadata?.coverURL, let remoteURL = URL(string: remoteStr) {
            AsyncImage(url: remoteURL) { phase in
                switch phase {
                case let .success(loaded):
                    loaded
                        .resizable()
                        .scaledToFill()
                case .empty:
                    fallbackIconPoster
                        .overlay(ProgressView().controlSize(.small))
                default:
                    fallbackIconPoster
                }
            }
        } else {
            fallbackIconPoster
        }
    }

    private var fallbackIconPoster: some View {
        ZStack {
            LinearGradient(
                colors: [Color.accentColor.opacity(0.22), Color.secondary.opacity(0.16)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            if let peIcon {
                peIcon
                    .resizable()
                    .scaledToFit()
                    .frame(width: 64, height: 64)
                    .shadow(radius: 4)
            } else {
                Image(systemName: "gamecontroller.fill")
                    .font(.system(size: 42))
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func posterBadges(metadata: GameMetadata?) -> some View {
        VStack {
            HStack {
                Spacer()
                if showBottleBadge {
                    Text(bottle.settings.name)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.ultraThinMaterial, in: Capsule())
                        .lineLimit(1)
                }
            }
            Spacer()
            HStack(alignment: .bottom) {
                if let score = metadata?.score, score > 0 {
                    Label(String(format: "%.1f", score), systemImage: "star.fill")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.yellow)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.black.opacity(0.65), in: Capsule())
                }
                Spacer()
                if program.isLaunching {
                    ProgressView()
                        .controlSize(.small)
                        .padding(6)
                        .background(.black.opacity(0.65), in: Circle())
                } else if isHovering {
                    Button {
                        runProgram()
                    } label: {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(.white, Color.accentColor)
                            .shadow(radius: 4)
                    }
                    .buttonStyle(.plain)
                    .help("button.run")
                }
            }
        }
        .padding(8)
    }

    private func loadCoverAndFallbackIcon(localURL: URL?, remoteCoverURL: String?) async {
        if let localURL {
            let loaded = await CoverImageCache.loadImage(for: localURL)
            guard !Task.isCancelled else { return }
            localCoverImage = loaded
            if loaded != nil {
                return
            }
        } else {
            localCoverImage = nil
        }

        guard remoteCoverURL == nil, peIcon == nil else { return }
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

    private func runProgram() {
        guard !program.isLaunching else { return }
        withAnimation(.easeIn(duration: 0.2)) {
            opening = true
        } completion: {
            withAnimation(.easeOut(duration: 0.12)) {
                opening = false
            }
        }
        entry.program.run()
    }
}
