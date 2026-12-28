//
//  PinCreationView.swift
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

struct PinCreationView: View {
    let bottle: Bottle
    let allBottles: [Bottle]
    let editingEntry: PinnedEntry?

    @State private var selectedBottleURL: URL
    @State private var fileURL: URL?
    @State private var gameName: String = ""
    @State private var originalName: String = ""
    @State private var developer: String = ""
    @State private var releaseDate: String = ""
    @State private var scoreText: String = ""
    @State private var summary: String = ""
    @State private var tags: [String] = []
    @State private var coverURL: String?
    @State private var initialCoverURL: String?
    @State private var localCoverFileName: String?
    @State private var cachedLocalCoverImage: Image?
    @State private var selectedSource: MetadataSource = .custom
    @State private var externalId: String?

    @State private var searchQuery: String = ""
    @State private var candidates: [GameMetadataCandidate] = []
    @State private var isRecognizing: Bool = false
    @State private var isSaving: Bool = false
    @State private var isDuplicate: Bool = false
    @State private var showCandidates: Bool = false
    @State private var enrichGeneration: Int = 0
    @State private var recognitionTask: Task<Void, Never>?

    @Environment(\.dismiss) private var dismiss

    init(bottle: Bottle, allBottles: [Bottle] = [], initialFileURL: URL) {
        self.bottle = bottle
        self.allBottles = allBottles.isEmpty ? [bottle] : allBottles
        self.editingEntry = nil
        self._selectedBottleURL = State(initialValue: bottle.url)
        self._fileURL = State(initialValue: initialFileURL)
        let fallbackTitle = initialFileURL.deletingPathExtension().lastPathComponent
        self._gameName = State(initialValue: fallbackTitle)
        self._searchQuery = State(initialValue: fallbackTitle)
    }

    init(bottle: Bottle, allBottles: [Bottle] = [], editingEntry: PinnedEntry) {
        self.bottle = bottle
        self.allBottles = allBottles.isEmpty ? [bottle] : allBottles
        self.editingEntry = editingEntry
        let meta = editingEntry.pin.metadata
        self._selectedBottleURL = State(initialValue: bottle.url)
        self._fileURL = State(initialValue: editingEntry.program.url)
        self._gameName = State(initialValue: editingEntry.pin.name)
        self._originalName = State(initialValue: meta?.originalName ?? "")
        self._developer = State(initialValue: meta?.developer ?? "")
        self._releaseDate = State(initialValue: meta?.releaseDate ?? "")
        self._scoreText = State(initialValue: meta?.score.map { String(format: "%.2f", $0) } ?? "")
        self._summary = State(initialValue: meta?.summary ?? "")
        self._tags = State(initialValue: meta?.tags ?? [])
        self._coverURL = State(initialValue: meta?.coverURL)
        self._initialCoverURL = State(initialValue: meta?.coverURL)
        self._localCoverFileName = State(initialValue: meta?.localCoverFileName)
        self._selectedSource = State(initialValue: meta?.source ?? .custom)
        self._externalId = State(initialValue: meta?.externalId)
        self._searchQuery = State(
            initialValue: meta?.localizedName ?? meta?.chineseName ?? meta?.originalName ?? editingEntry.pin.name
        )
    }

    private var targetBottle: Bottle {
        allBottles.first(where: { $0.url == selectedBottleURL }) ?? bottle
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if isRecognizing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("pin.recognizing")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.08))
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        fileAndContainerSection
                        searchSection
                        if showCandidates {
                            candidatesListSection
                        }
                        metadataEditorSection
                    }
                    .padding(18)
                }
            }
            .navigationTitle(editingEntry == nil ? "pin.title" : "library.editMetadata")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("create.cancel") {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(editingEntry == nil ? "pin.create" : "button.save") {
                        Task { await savePin() }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(
                        gameName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || fileURL == nil
                            || isSaving
                            || isRecognizing
                    )
                }
            }
            .alert("pin.error.title", isPresented: $isDuplicate) {
                Button("button.ok", role: .cancel) {}
            } message: {
                Text("pin.error.duplicate.\(fileURL?.lastPathComponent ?? "unknown")")
            }
            .task {
                if editingEntry == nil, let fileURL {
                    recognitionTask?.cancel()
                    recognitionTask = Task {
                        await runAutoRecognition(for: fileURL)
                    }
                }
            }
            .onDisappear {
                recognitionTask?.cancel()
            }
        }
        .frame(width: 680, height: 560)
    }

    private var fileAndContainerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("pin.path")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(fileURL?.prettyPath() ?? "-")
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                if editingEntry == nil {
                    Button("create.browse") {
                        PinAddView.pickExecutableFile(
                            defaultDirectory: fileURL?.deletingLastPathComponent()
                                ?? PinAddView.defaultGamePickerDirectory
                        ) { picked in
                            fileURL = picked
                            recognitionTask?.cancel()
                            recognitionTask = Task {
                                await runAutoRecognition(for: picked)
                            }
                        }
                    }
                    .controlSize(.small)
                }
            }

            if editingEntry == nil && allBottles.count > 1 {
                Picker("detail.container", selection: $selectedBottleURL) {
                    ForEach(allBottles) { item in
                        Text(item.settings.name).tag(item.url)
                    }
                }
                .pickerStyle(.menu)
            }
        }
        .padding(12)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
    }

    private var searchSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("pin.searchPlaceholder", text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        startManualSearch()
                    }

                Button {
                    startManualSearch()
                } label: {
                    Label("pin.searchButton", systemImage: "magnifyingglass")
                }
                .disabled(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if !candidates.isEmpty {
                    Button {
                        withAnimation { showCandidates.toggle() }
                    } label: {
                        Text(
                            showCandidates
                                ? String(localized: "pin.hideCandidates")
                                : String(format: String(localized: "pin.showCandidates"), candidates.count)
                        )
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    private var candidatesListSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("pin.candidatesTitle")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(candidates) { candidate in
                        candidateRow(candidate)
                    }
                }
            }
            .frame(maxHeight: 160)
        }
        .padding(10)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }

    private func candidateRow(_ candidate: GameMetadataCandidate) -> some View {
        Button {
            applyCandidate(candidate)
            withAnimation { showCandidates = false }
        } label: {
            HStack(spacing: 10) {
                if let urlStr = candidate.metadata.coverURL, let url = URL(string: urlStr) {
                    Color.clear
                        .frame(width: 36, height: 48)
                        .overlay {
                            AsyncImage(url: url) { phase in
                                if case let .success(image) = phase {
                                    image.resizable().scaledToFill()
                                } else {
                                    Color.secondary.opacity(0.2)
                                }
                            }
                        }
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(candidate.displayName)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    HStack(spacing: 8) {
                        Text(candidate.metadata.source.displayName)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                        if let dev = candidate.metadata.developer {
                            Text(dev).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        if let date = candidate.metadata.releaseDate {
                            Text(date).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
            }
            .padding(6)
            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var metadataEditorSection: some View {
        HStack(alignment: .top, spacing: 16) {
            coverPreviewBox
            VStack(alignment: .leading, spacing: 10) {
                labeledField("pin.name", text: $gameName)
                labeledField("pin.originalName", text: $originalName)
                HStack(spacing: 10) {
                    labeledField("detail.developer", text: $developer)
                    labeledField("detail.releaseDate", text: $releaseDate)
                    labeledField("detail.score", text: $scoreText)
                        .frame(width: 90)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("detail.summary")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    TextEditor(text: $summary)
                        .font(.body)
                        .frame(minHeight: 110, maxHeight: 150)
                        .padding(4)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                        )
                }
            }
        }
    }

    private var coverPreviewBox: some View {
        VStack(spacing: 8) {
            Color.clear
                .frame(width: 135, height: 180)
                .overlay {
                    if let cachedLocalCoverImage {
                        cachedLocalCoverImage.resizable().scaledToFill()
                    } else if let coverURL, let url = URL(string: coverURL) {
                        AsyncImage(url: url) { phase in
                            if case let .success(image) = phase {
                                image.resizable().scaledToFill()
                            } else {
                                placeholderCover
                            }
                        }
                    } else {
                        placeholderCover
                    }
                }
                .task(id: localCoverFileName) {
                    guard let localName = localCoverFileName else {
                        cachedLocalCoverImage = nil
                        return
                    }
                    let coverFileURL = targetBottle.coversFolderURL.appending(path: localName)
                    cachedLocalCoverImage = await Task.detached(priority: .utility) {
                        guard let img = NSImage(contentsOf: coverFileURL) else { return nil as Image? }
                        return Image(nsImage: img)
                    }.value
                }
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                )

            Text(selectedSource.displayName)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
    }

    private var placeholderCover: some View {
        ZStack {
            Color.secondary.opacity(0.12)
            Image(systemName: "photo")
                .font(.title2)
                .foregroundStyle(.secondary)
        }
    }

    private func labeledField(_ label: LocalizedStringKey, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField(label, text: text)
                .textFieldStyle(.roundedBorder)
        }
    }

    private func runAutoRecognition(for url: URL) async {
        enrichGeneration += 1
        let generation = enrichGeneration
        isRecognizing = true
        // 在后台提取 PE 与目录线索，避免弹窗初始化阶段在主线程解析可执行文件
        let extracted = await Task.detached(priority: .userInitiated) {
            GameMetadataExtractor.extractQuery(from: url)
        }.value
        guard !Task.isCancelled, generation == enrichGeneration else { return }
        searchQuery = extracted.searchQuery
        let result = await GameMetadataService.autoRecognize(extracted: extracted)
        guard !Task.isCancelled, generation == enrichGeneration else { return }
        isRecognizing = false

        searchQuery = result.query
        candidates = result.candidates
        if let best = result.bestMetadata {
            applyMetadata(best, displayName: result.bestDisplayName)
        } else {
            gameName = result.bestDisplayName
        }
    }

    private func startManualSearch() {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        recognitionTask?.cancel()
        recognitionTask = Task {
            await searchManually(query: trimmed)
        }
    }

    private func searchManually(query: String) async {
        enrichGeneration += 1
        let generation = enrichGeneration
        isRecognizing = true
        for await partial in GameMetadataService.searchStream(query: query) {
            guard !Task.isCancelled, generation == enrichGeneration else { return }
            candidates = partial
            if !partial.isEmpty {
                showCandidates = true
            }
        }
        guard !Task.isCancelled, generation == enrichGeneration else { return }
        isRecognizing = false
    }

    private func applyCandidate(_ candidate: GameMetadataCandidate) {
        recognitionTask?.cancel()
        enrichGeneration += 1
        let generation = enrichGeneration

        guard GameMetadataService.needsLocalizationEnrichment(candidate.metadata) else {
            isRecognizing = false
            applyMetadata(candidate.metadata, displayName: candidate.displayName)
            return
        }

        // 仍需补全目标语言资料时，不先把未本地化的英文标题与简介写入表单造成闪烁
        coverURL = candidate.metadata.coverURL
        localCoverFileName = nil
        selectedSource = candidate.metadata.source
        externalId = candidate.metadata.externalId

        recognitionTask = Task {
            isRecognizing = true
            let enriched = await GameMetadataService.enrichCandidate(candidate)
            await MainActor.run {
                guard !Task.isCancelled, generation == enrichGeneration else { return }
                isRecognizing = false
                applyMetadata(enriched.metadata, displayName: enriched.displayName)
            }
        }
    }

    private func applyMetadata(_ metadata: GameMetadata, displayName: String) {
        gameName = displayName
        originalName = metadata.originalName ?? ""
        developer = metadata.developer ?? ""
        releaseDate = metadata.releaseDate ?? ""
        scoreText = metadata.score.map { String(format: "%.2f", $0) } ?? ""
        summary = metadata.summary ?? ""
        tags = metadata.tags
        coverURL = metadata.coverURL
        localCoverFileName = nil
        selectedSource = metadata.source
        externalId = metadata.externalId
    }

    private func savePin() async {
        guard let fileURL else { return }
        let trimmedName = gameName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }

        if editingEntry == nil && targetBottle.settings.pins.contains(where: { $0.url == fileURL }) {
            isDuplicate = true
            return
        }

        isSaving = true
        var resolvedLocalCover = localCoverFileName
        if let coverURL, (resolvedLocalCover == nil || coverURL != initialCoverURL) {
            resolvedLocalCover = await GameMetadataExtractor.cacheCoverImage(
                from: coverURL,
                into: targetBottle
            )
        }

        let builtMetadata = GameMetadata(
            originalName: originalName.trimmedNonEmpty,
            chineseName: PreferredMetadataLanguage.current().isChinese ? trimmedName.trimmedNonEmpty : nil,
            localizedName: trimmedName.trimmedNonEmpty,
            developer: developer.trimmedNonEmpty,
            releaseDate: releaseDate.trimmedNonEmpty,
            score: Double(scoreText.trimmingCharacters(in: .whitespacesAndNewlines)),
            summary: summary.trimmedNonEmpty,
            tags: tags,
            coverURL: coverURL,
            localCoverFileName: resolvedLocalCover,
            source: selectedSource,
            externalId: externalId
        )

        if editingEntry != nil {
            targetBottle.updatePin(at: fileURL, name: trimmedName, metadata: builtMetadata)
        } else {
            targetBottle.settings.pins.append(PinnedProgram(name: trimmedName, url: fileURL, metadata: builtMetadata))
        }
        await targetBottle.refreshProgramsInBackground(includeStartMenu: false)
        isSaving = false
        dismiss()
    }
}
