//
//  BottleView.swift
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

import SwiftUI
import UniformTypeIdentifiers
import GalvadosKit

enum BottleStage {
    case config
    case programs
    case processes
}

struct BottleView: View {
    @ObservedObject var bottle: Bottle
    @Binding var showAllBottles: Bool
    @EnvironmentObject var bottleVM: BottleVM

    @State private var path = NavigationPath()
    @State private var searchText: String = ""
    @State private var pendingCreateFileURL: URL?
    @State private var editingEntry: PinnedEntry?
    @State private var isDropTargeted: Bool = false

    private let gridLayout = [GridItem(.adaptive(minimum: 155, maximum: 195), spacing: 18)]

    private var availableBottles: [Bottle] {
        bottleVM.bottles.filter(\.isAvailable)
    }

    private var displayedEntries: [PinnedEntry] {
        let baseEntries: [PinnedEntry]
        if showAllBottles {
            baseEntries = availableBottles.flatMap(\.pinnedPrograms)
        } else {
            baseEntries = bottle.pinnedPrograms
        }

        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return baseEntries }

        return baseEntries.filter { entry in
            GameMetadataExtractor.matchesLibrarySearch(entry: entry, query: trimmed)
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if displayedEntries.isEmpty && searchText.isEmpty {
                    emptyLibraryView
                } else if displayedEntries.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    ScrollView {
                        LazyVGrid(columns: gridLayout, alignment: .leading, spacing: 18) {
                            ForEach(displayedEntries) { entry in
                                PinView(
                                    bottle: entry.bottle,
                                    entry: entry,
                                    showBottleBadge: showAllBottles,
                                    path: $path
                                ) { target in
                                    editingEntry = target
                                }
                            }
                            PinAddView(bottle: bottle) { pickedURL in
                                pendingCreateFileURL = pickedURL
                            }
                        }
                        .padding(20)
                    }
                }
            }
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                        .background(Color.accentColor.opacity(0.08))
                        .padding(12)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDrop(providers: providers)
            }
            .searchable(text: $searchText, prompt: "library.search.prompt")
            .toolbar {
                ToolbarSpacer(.fixed, placement: .primaryAction)
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showAllBottles.toggle()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: showAllBottles ? "checkmark.circle.fill" : "square.stack.3d.up")
                                .imageScale(.medium)
                                .foregroundStyle(showAllBottles ? Color.accentColor : Color.secondary)
                            Text("library.showAllBottles")
                                .font(.callout.weight(showAllBottles ? .medium : .regular))
                                .lineLimit(1)
                        }
                        .padding(.leading, 10)
                        .padding(.trailing, 12)
                        .padding(.vertical, 4)
                        .fixedSize(horizontal: true, vertical: false)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("library.showAllBottles")
                }
            }
            .onAppear {
                refreshPrograms()
            }
            .onChange(of: bottle.url) {
                path = NavigationPath()
                refreshPrograms()
            }
            .onChange(of: showAllBottles) { _, showAll in
                if showAll {
                    refreshAllAvailableBottles()
                }
            }
            .onChange(of: bottle.isAvailable) { _, isAvailable in
                if isAvailable {
                    refreshPrograms()
                }
            }
            .disabled(!bottle.isAvailable && !showAllBottles)
            .navigationTitle(
                showAllBottles
                    ? String(localized: "sidebar.gameLibrary")
                    : "\(bottle.settings.name) - \(String(localized: "sidebar.gameLibrary"))"
            )
            .sheet(item: $pendingCreateFileURL) { fileURL in
                PinCreationView(
                    bottle: bottle,
                    allBottles: availableBottles,
                    initialFileURL: fileURL
                )
            }
            .sheet(item: $editingEntry) { target in
                PinCreationView(
                    bottle: target.bottle,
                    allBottles: availableBottles,
                    editingEntry: target
                )
            }
            .onChange(of: bottle.settings) { oldValue, newValue in
                guard oldValue != newValue else { return }
                BottleVM.shared.bottles = BottleVM.shared.bottles
            }
            .navigationDestination(for: PinnedEntry.self) { entry in
                GameDetailView(
                    bottle: entry.bottle,
                    entry: entry,
                    path: $path,
                    allBottles: availableBottles
                )
            }
            .navigationDestination(for: Program.self) { program in
                ProgramView(program: program)
            }
        }
    }

    private var emptyLibraryView: some View {
        VStack(spacing: 14) {
            Image(systemName: "gamecontroller")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("library.empty.title")
                .font(.title3.weight(.semibold))
            Text("library.empty.subtitle")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button {
                let defaultDir = bottle.url.appending(path: "drive_c")
                PinAddView.pickExecutableFile(defaultDirectory: defaultDir) { pickedURL in
                    pendingCreateFileURL = pickedURL
                }
            } label: {
                Label("library.addGame", systemImage: "plus")
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) })
        else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            guard let data = item as? Data,
                  let url = URL(dataRepresentation: data, relativeTo: nil) else {
                return
            }
            let ext = url.pathExtension.lowercased()
            guard ["exe", "bat", "msi"].contains(ext) else { return }
            Task { @MainActor in
                pendingCreateFileURL = url
            }
        }
        return true
    }

    private func refreshPrograms() {
        Task { @MainActor in
            await bottle.refreshProgramsInBackground(includeStartMenu: true)
        }
        if showAllBottles {
            refreshAllAvailableBottles()
        }
    }

    private func refreshAllAvailableBottles() {
        let others = availableBottles.filter { $0.url != bottle.url }
        Task { @MainActor in
            for item in others {
                await item.refreshProgramsInBackground(includeStartMenu: true)
            }
        }
    }
}
