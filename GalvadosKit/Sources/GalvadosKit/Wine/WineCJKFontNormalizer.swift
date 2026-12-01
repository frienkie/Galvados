//
//  WineCJKFontNormalizer.swift
//  WhiskyKit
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

import Foundation
import os

// swiftlint:disable file_length type_body_length

/// Builds Wine-compatible copies of macOS CJK system fonts with Windows-standard
/// `unitsPerEm` vertical metrics (`usWinAscent + usWinDescent == unitsPerEm`,
/// `lineGap == 0`), fixed `500`-unit half-width ASCII glyphs (via OpenType `GSUB`
/// `hwid`), and clean `nameID = 1` Win32 GDI family names so both CJK and
/// uppercase English glyphs never clip in fixed-cell `CreateFont` rendering.
public enum WineCJKFontNormalizer {
    public static let fontCacheMarker = ".whisky-cjk-fonts-v2"
    public static let sansFontFileName = "WhiskySansCJK.ttc"
    public static let panFontFileName = "WhiskyPanCJK.ttf"

    private static let hiraginoSansGBPath = "/System/Library/Fonts/Hiragino Sans GB.ttc"
    private static let arialUnicodePath = "/System/Library/Fonts/Supplemental/Arial Unicode.ttf"

    private struct FacePatchConfig {
        let family: String
        let subfamily: String
        let fullName: String
        let postScriptName: String
        let weightClass: UInt16
        let fsSelection: UInt16
        let macStyle: UInt16
        let ascentRatio: Double
        let clampTildeAdvanceToHalfWidth: Bool
    }

    private struct TableEntry {
        let directoryEntryOffset: Int
        let offset: Int
        let length: Int
    }

    private struct NameRecordEntry {
        let platformID: UInt16
        let encodingID: UInt16
        let languageID: UInt16
        let nameID: UInt16
        let payload: Data
    }

    private struct Fmt12Run {
        let startChar: UInt32
        var endChar: UInt32
        let startGID: UInt32
    }

    /// Ensures `WhiskySansCJK.ttc` and `WhiskyPanCJK.ttf` exist as normalized
    /// regular files inside `wineFontsFolder`.
    public static func ensureNormalizedFonts(in wineFontsFolder: URL) {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: wineFontsFolder.path(percentEncoded: false)) else {
            return
        }

        let markerURL = wineFontsFolder.appending(path: fontCacheMarker)
        let sansURL = wineFontsFolder.appending(path: sansFontFileName)
        let panURL = wineFontsFolder.appending(path: panFontFileName)

        let hasCurrentMarker = isRegularFile(markerURL)
        let hasValidSans = hasCurrentMarker && isRegularFile(sansURL)
        let hasValidPan = hasCurrentMarker && isRegularFile(panURL)

        if hasValidSans && hasValidPan {
            return
        }

        if let entries = try? fileManager.contentsOfDirectory(at: wineFontsFolder, includingPropertiesForKeys: nil) {
            for entry in entries where entry.lastPathComponent.hasPrefix(".whisky-cjk-fonts-v") &&
                entry.lastPathComponent != fontCacheMarker {
                try? fileManager.removeItem(at: entry)
            }
        }

        var builtSans = hasValidSans
        var builtPan = hasValidPan

        if !hasValidSans {
            if itemExistsEvenIfBrokenSymlink(sansURL) {
                try? fileManager.removeItem(at: sansURL)
            }
            let hiraginoURL = URL(fileURLWithPath: hiraginoSansGBPath)
            if fileManager.fileExists(atPath: hiraginoSansGBPath) {
                do {
                    let sansData = try buildNormalizedSansTTC(from: hiraginoURL)
                    try sansData.write(to: sansURL, options: .atomic)
                    builtSans = true
                } catch {
                    Logger.wineKit.error("Failed to build \(sansFontFileName): \(error)")
                }
            }
        }

        if !hasValidPan {
            if itemExistsEvenIfBrokenSymlink(panURL) {
                try? fileManager.removeItem(at: panURL)
            }
            let arialURL = URL(fileURLWithPath: arialUnicodePath)
            if fileManager.fileExists(atPath: arialUnicodePath) {
                do {
                    let panData = try buildNormalizedPanTTF(from: arialURL)
                    try panData.write(to: panURL, options: .atomic)
                    builtPan = true
                } catch {
                    Logger.wineKit.error("Failed to build \(panFontFileName): \(error)")
                }
            }
        }

        if builtSans || builtPan {
            try? Data("2".utf8).write(to: markerURL, options: .atomic)
        }
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        let path = url.path(percentEncoded: false)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return false
        }
        return (attrs[.type] as? FileAttributeType) == .typeRegular
    }

    private static func itemExistsEvenIfBrokenSymlink(_ url: URL) -> Bool {
        let path = url.path(percentEncoded: false)
        return (try? FileManager.default.attributesOfItem(atPath: path)) != nil
    }

    static func buildNormalizedSansTTC(from sourceURL: URL) throws -> Data {
        var data = try Data(contentsOf: sourceURL)
        guard data.readUInt32BE(at: 0) == 0x74746366, // "ttcf"
              let numFonts = data.readUInt32BE(at: 8),
              numFonts >= 1 else {
            throw CocoaError(.fileReadCorruptFile)
        }

        var selectedOffsets: [UInt32] = []
        for index in 0..<Int(numFonts) {
            guard let faceOffset = data.readUInt32BE(at: 12 + index * 4) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if readUnitsPerEm(in: data, directoryOffset: Int(faceOffset)) == 1000 {
                selectedOffsets.append(faceOffset)
            }
        }

        let selectedFaces = Array(selectedOffsets.prefix(2))
        guard let firstOffset = selectedFaces.first,
              Int(firstOffset) >= 12 + selectedFaces.count * 4 else {
            throw CocoaError(.fileReadCorruptFile)
        }

        // Rewrite TTC v1 header in-place before the first face directory.
        guard data.writeUInt32BE(0x00010000, at: 4),
              data.writeUInt32BE(UInt32(selectedFaces.count), at: 8) else {
            throw CocoaError(.fileWriteUnknown)
        }
        for (idx, faceOffset) in selectedFaces.enumerated() {
            guard data.writeUInt32BE(faceOffset, at: 12 + idx * 4) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }

        let regularConfig = FacePatchConfig(
            family: "Whisky Sans CJK",
            subfamily: "Regular",
            fullName: "Whisky Sans CJK",
            postScriptName: "WhiskySansCJK-Regular",
            weightClass: 400,
            fsSelection: 0x0040,
            macStyle: 0,
            ascentRatio: 0.88,
            clampTildeAdvanceToHalfWidth: true
        )
        guard patchFace(&data, directoryOffset: Int(firstOffset), config: regularConfig) else {
            throw CocoaError(.fileReadCorruptFile)
        }

        if selectedFaces.count > 1 {
            let boldConfig = FacePatchConfig(
                family: "Whisky Sans CJK",
                subfamily: "Bold",
                fullName: "Whisky Sans CJK Bold",
                postScriptName: "WhiskySansCJK-Bold",
                weightClass: 700,
                fsSelection: 0x0020,
                macStyle: 1,
                ascentRatio: 0.88,
                clampTildeAdvanceToHalfWidth: true
            )
            guard patchFace(&data, directoryOffset: Int(selectedFaces[1]), config: boldConfig) else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }

        if let entries = readTableDirectory(in: data, directoryOffset: Int(firstOffset)),
           let gsub = entries["GSUB"],
           let cmap = entries["cmap"] {
            let hwidMap = extractGSUBHalfWidthMap(in: data, gsubEntry: gsub)
            if let newCmap = buildHalfWidthPatchedCmap(in: data, cmapEntry: cmap, hwidMap: hwidMap),
               let writtenOffset = writeCmapTable(in: &data, entry: cmap, newCmap: newCmap),
               let updatedLength = UInt32(exactly: newCmap.count),
               let writtenOffsetU32 = UInt32(exactly: writtenOffset) {
                let checksum = calculateTableChecksum(data, offset: writtenOffset, length: newCmap.count)
                for faceOffset in selectedFaces {
                    if let faceEntries = readTableDirectory(in: data, directoryOffset: Int(faceOffset)),
                       let faceCmap = faceEntries["cmap"] {
                        _ = data.writeUInt32BE(checksum, at: faceCmap.directoryEntryOffset + 4)
                        _ = data.writeUInt32BE(writtenOffsetU32, at: faceCmap.directoryEntryOffset + 8)
                        _ = data.writeUInt32BE(updatedLength, at: faceCmap.directoryEntryOffset + 12)
                    }
                }
            }
        }

        return data
    }

    static func buildNormalizedPanTTF(from sourceURL: URL) throws -> Data {
        var data = try Data(contentsOf: sourceURL)
        let config = FacePatchConfig(
            family: "Whisky PanCJK",
            subfamily: "Regular",
            fullName: "Whisky PanCJK",
            postScriptName: "WhiskyPanCJK-Regular",
            weightClass: 400,
            fsSelection: 0x0040,
            macStyle: 0,
            ascentRatio: 0.885,
            clampTildeAdvanceToHalfWidth: false
        )
        guard patchFace(&data, directoryOffset: 0, config: config) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return data
    }

    private static func readTableDirectory(in data: Data, directoryOffset: Int) -> [String: TableEntry]? {
        guard let numTables = data.readUInt16BE(at: directoryOffset + 4),
              numTables > 0 else {
            return nil
        }
        var entries: [String: TableEntry] = [:]
        for index in 0..<Int(numTables) {
            let entryOffset = directoryOffset + 12 + index * 16
            guard entryOffset + 16 <= data.count,
                  let tag = String(data: data.subdata(in: entryOffset..<(entryOffset + 4)), encoding: .ascii),
                  let tableOffset = data.readUInt32BE(at: entryOffset + 8),
                  let tableLength = data.readUInt32BE(at: entryOffset + 12) else {
                return nil
            }
            entries[tag] = TableEntry(
                directoryEntryOffset: entryOffset,
                offset: Int(tableOffset),
                length: Int(tableLength)
            )
        }
        return entries
    }

    private static func readUnitsPerEm(in data: Data, directoryOffset: Int) -> UInt16? {
        guard let entries = readTableDirectory(in: data, directoryOffset: directoryOffset),
              let head = entries["head"],
              head.length >= 20 else {
            return nil
        }
        return data.readUInt16BE(at: head.offset + 18)
    }

    private static func patchFace(_ data: inout Data, directoryOffset: Int, config: FacePatchConfig) -> Bool {
        guard let entries = readTableDirectory(in: data, directoryOffset: directoryOffset),
              let head = entries["head"], head.length >= 46,
              let hhea = entries["hhea"], hhea.length >= 10,
              let os2 = entries["OS/2"], os2.length >= 78,
              let name = entries["name"],
              let upm = data.readUInt16BE(at: head.offset + 18), upm > 0 else {
            return false
        }

        let asc = Int((Double(upm) * config.ascentRatio).rounded())
        let desc = Int(upm) - asc
        guard let ascI16 = Int16(exactly: asc),
              let descNegI16 = Int16(exactly: -desc),
              let ascU16 = UInt16(exactly: asc),
              let descU16 = UInt16(exactly: desc) else {
            return false
        }

        // Update head.macStyle
        guard data.writeUInt16BE(config.macStyle, at: head.offset + 44),
              writeChecksum(in: &data, entry: head) else {
            return false
        }

        // Update OS/2 vertical metrics & weight/selection flags
        guard data.writeUInt16BE(config.weightClass, at: os2.offset + 4),
              data.writeUInt16BE(config.fsSelection, at: os2.offset + 62),
              data.writeInt16BE(ascI16, at: os2.offset + 68),
              data.writeInt16BE(descNegI16, at: os2.offset + 70),
              data.writeInt16BE(0, at: os2.offset + 72),
              data.writeUInt16BE(ascU16, at: os2.offset + 74),
              data.writeUInt16BE(descU16, at: os2.offset + 76),
              writeChecksum(in: &data, entry: os2) else {
            return false
        }

        // Update hhea vertical metrics
        guard data.writeInt16BE(ascI16, at: hhea.offset + 4),
              data.writeInt16BE(descNegI16, at: hhea.offset + 6),
              data.writeInt16BE(0, at: hhea.offset + 8),
              writeChecksum(in: &data, entry: hhea) else {
            return false
        }

        if config.clampTildeAdvanceToHalfWidth,
           hhea.length >= 36,
           let hmtx = entries["hmtx"],
           let numHMetrics = data.readUInt16BE(at: hhea.offset + 34),
           numHMetrics > 95,
           hmtx.length >= 96 * 4 {
            _ = data.writeUInt16BE(500, at: hmtx.offset + 95 * 4)
            _ = writeChecksum(in: &data, entry: hmtx)
        }

        // Replace name table with clean Win32 GDI family names
        let newName = buildNameTable(
            family: config.family,
            subfamily: config.subfamily,
            fullName: config.fullName,
            postScriptName: config.postScriptName
        )
        return replaceNameTable(in: &data, entry: name, newName: newName)
    }

    // MARK: - GSUB `hwid` Half-Width ASCII cmap Remapping

    private static func writeCmapTable(in data: inout Data, entry: TableEntry, newCmap: Data) -> Int? {
        if newCmap.count <= entry.length {
            guard entry.offset + entry.length <= data.count else { return nil }
            data.replaceSubrange(entry.offset..<(entry.offset + newCmap.count), with: newCmap)
            if newCmap.count < entry.length {
                let padding = Data(count: entry.length - newCmap.count)
                data.replaceSubrange((entry.offset + newCmap.count)..<(entry.offset + entry.length), with: padding)
            }
            return entry.offset
        }
        let rem = data.count % 4
        if rem != 0 {
            data.append(Data(count: 4 - rem))
        }
        let appendedOffset = data.count
        data.append(newCmap)
        return appendedOffset
    }

    private static func extractGSUBHalfWidthMap(in data: Data, gsubEntry: TableEntry) -> [UInt16: UInt16] {
        guard gsubEntry.length >= 10,
              let featureListRel = data.readUInt16BE(at: gsubEntry.offset + 6),
              let lookupListRel = data.readUInt16BE(at: gsubEntry.offset + 8) else {
            return [:]
        }

        let fl = gsubEntry.offset + Int(featureListRel)
        let ll = gsubEntry.offset + Int(lookupListRel)
        guard let featureCount = data.readUInt16BE(at: fl),
              let lookupCount = data.readUInt16BE(at: ll) else {
            return [:]
        }

        var hwidLookups: [UInt16] = []
        for idx in 0..<Int(featureCount) {
            let recOffset = fl + 2 + idx * 6
            guard recOffset + 6 <= data.count else { continue }
            let tag = String(data: data.subdata(in: recOffset..<(recOffset + 4)), encoding: .ascii)
            guard tag == "hwid", let foff = data.readUInt16BE(at: recOffset + 4) else { continue }
            let frec = fl + Int(foff)
            guard let lcnt = data.readUInt16BE(at: frec + 2) else { continue }
            for li in 0..<Int(lcnt) {
                if let lidx = data.readUInt16BE(at: frec + 4 + li * 2) {
                    hwidLookups.append(lidx)
                }
            }
        }

        var map: [UInt16: UInt16] = [:]
        for lidx in hwidLookups where lidx < lookupCount {
            guard let lrel = data.readUInt16BE(at: ll + 2 + Int(lidx) * 2) else { continue }
            let loff = ll + Int(lrel)
            guard let lookupType = data.readUInt16BE(at: loff),
                  let subCount = data.readUInt16BE(at: loff + 4) else {
                continue
            }
            for si in 0..<Int(subCount) {
                guard let srel = data.readUInt16BE(at: loff + 6 + si * 2) else { continue }
                parseSingleSubst(
                    in: data, subtableOffset: loff + Int(srel), lookupType: lookupType, into: &map
                )
            }
        }
        return map
    }

    private static func parseSingleSubst(
        in data: Data, subtableOffset: Int, lookupType: UInt16, into map: inout [UInt16: UInt16]
    ) {
        var soff = subtableOffset
        var effType = lookupType
        if effType == 7 {
            guard let extType = data.readUInt16BE(at: soff + 2),
                  let extRel = data.readUInt32BE(at: soff + 4) else {
                return
            }
            soff += Int(extRel)
            effType = extType
        }
        guard effType == 1,
              let substFormat = data.readUInt16BE(at: soff),
              let covRel = data.readUInt16BE(at: soff + 2) else {
            return
        }

        let coverage = parseCoverage(in: data, offset: soff + Int(covRel))
        if substFormat == 1, let delta = data.readInt16BE(at: soff + 4) {
            for gid in coverage {
                map[gid] = UInt16(truncatingIfNeeded: Int(gid) + Int(delta))
            }
        } else if substFormat == 2, let glyphCount = data.readUInt16BE(at: soff + 4) {
            for (idx, gid) in coverage.prefix(Int(glyphCount)).enumerated() {
                if let sub = data.readUInt16BE(at: soff + 6 + idx * 2) {
                    map[gid] = sub
                }
            }
        }
    }

    private static func parseCoverage(in data: Data, offset: Int) -> [UInt16] {
        guard let fmt = data.readUInt16BE(at: offset),
              let count = data.readUInt16BE(at: offset + 2) else {
            return []
        }
        if fmt == 1 {
            return (0..<Int(count)).compactMap { data.readUInt16BE(at: offset + 4 + $0 * 2) }
        }
        guard fmt == 2 else { return [] }
        var glyphs: [UInt16] = []
        for idx in 0..<Int(count) {
            let rec = offset + 4 + idx * 6
            if let start = data.readUInt16BE(at: rec),
               let end = data.readUInt16BE(at: rec + 2),
               start <= end {
                glyphs.append(contentsOf: start...end)
            }
        }
        return glyphs
    }

    private static func buildHalfWidthPatchedCmap(
        in data: Data, cmapEntry: TableEntry, hwidMap: [UInt16: UInt16]
    ) -> Data? {
        guard !hwidMap.isEmpty,
              let numSubtables = data.readUInt16BE(at: cmapEntry.offset + 2) else {
            return nil
        }

        var so4: Int?
        var so12: Int?
        for idx in 0..<Int(numSubtables) {
            let rec = cmapEntry.offset + 4 + idx * 8
            guard let pid = data.readUInt16BE(at: rec),
                  let eid = data.readUInt16BE(at: rec + 2),
                  let rel = data.readUInt32BE(at: rec + 4) else {
                continue
            }
            if pid == 3, eid == 1 { so4 = cmapEntry.offset + Int(rel) }
            if pid == 3, eid == 10 { so12 = cmapEntry.offset + Int(rel) }
        }

        guard let fmt4Offset = so4, let fmt12Offset = so12,
              let fmt4 = patchCmapFormat4(in: data, offset: fmt4Offset, hwidMap: hwidMap),
              let fmt12 = patchCmapFormat12(in: data, offset: fmt12Offset, hwidMap: hwidMap) else {
            return nil
        }

        let fmt4Rel = UInt32(4 + 4 * 8)
        let fmt12Rel = fmt4Rel + UInt32(fmt4.count)
        var out = Data()
        out.appendUInt16BE(0)
        out.appendUInt16BE(4)
        for (pid, eid, rel) in [(UInt16(0), UInt16(3), fmt4Rel),
                                (UInt16(0), UInt16(4), fmt12Rel),
                                (UInt16(3), UInt16(1), fmt4Rel),
                                (UInt16(3), UInt16(10), fmt12Rel)] {
            out.appendUInt16BE(pid)
            out.appendUInt16BE(eid)
            out.appendUInt32BE(rel)
        }
        out.append(fmt4)
        out.append(fmt12)
        return out
    }

    private static func patchCmapFormat4(in data: Data, offset: Int, hwidMap: [UInt16: UInt16]) -> Data? {
        guard let origLen = data.readUInt16BE(at: offset + 2),
              offset + Int(origLen) <= data.count else {
            return nil
        }
        var fmt4 = Data(data[offset..<(offset + Int(origLen))])
        guard fmt4.readUInt16BE(at: 0) == 4,
              let segX2U16 = fmt4.readUInt16BE(at: 6) else {
            return nil
        }

        let segX2 = Int(segX2U16)
        let segCount = segX2 / 2
        let roBase = 16 + 3 * segX2

        for seg in 0..<segCount {
            guard let endCode = fmt4.readUInt16BE(at: 14 + seg * 2),
                  let startCode = fmt4.readUInt16BE(at: 16 + segX2 + seg * 2),
                  startCode <= endCode,
                  startCode <= 0x024F,
                  startCode != 0xFFFF,
                  let idDelta = fmt4.readInt16BE(at: 16 + 2 * segX2 + seg * 2) else {
                continue
            }

            let roPos = roBase + seg * 2
            guard let ro = fmt4.readUInt16BE(at: roPos) else { continue }
            var gids: [UInt16] = []
            var changed = false

            for cp in Int(startCode)...Int(endCode) {
                var gid: UInt16
                if ro == 0 {
                    gid = UInt16(truncatingIfNeeded: cp + Int(idDelta))
                } else {
                    let glyphPos = roPos + Int(ro) + (cp - Int(startCode)) * 2
                    let raw = fmt4.readUInt16BE(at: glyphPos) ?? 0
                    gid = raw != 0 ? UInt16(truncatingIfNeeded: Int(raw) + Int(idDelta)) : 0
                }
                if (0x0020...0x024F).contains(cp), let mapped = hwidMap[gid] {
                    gid = mapped
                    changed = true
                }
                gids.append(gid)
            }

            if changed {
                let arrOff = fmt4.count
                guard let relOff = UInt16(exactly: arrOff - roPos) else { return nil }
                for gid in gids {
                    fmt4.appendUInt16BE(gid)
                }
                _ = fmt4.writeInt16BE(0, at: 16 + 2 * segX2 + seg * 2)
                _ = fmt4.writeUInt16BE(relOff, at: roPos)
            }
        }

        guard let updatedLen = UInt16(exactly: fmt4.count) else { return nil }
        _ = fmt4.writeUInt16BE(updatedLen, at: 2)
        return fmt4
    }

    private static func patchCmapFormat12(in data: Data, offset: Int, hwidMap: [UInt16: UInt16]) -> Data? {
        guard data.readUInt16BE(at: offset) == 12,
              let numGroups = data.readUInt32BE(at: offset + 12) else {
            return nil
        }

        var groupsData = Data()
        var groupCount: UInt32 = 0

        for idx in 0..<Int(numGroups) {
            let grpOffset = offset + 16 + idx * 12
            guard let sc = data.readUInt32BE(at: grpOffset),
                  let ec = data.readUInt32BE(at: grpOffset + 4),
                  let sg = data.readUInt32BE(at: grpOffset + 8),
                  sc <= ec else {
                return nil
            }
            if sc > 0x024F {
                groupsData.appendUInt32BE(sc)
                groupsData.appendUInt32BE(ec)
                groupsData.appendUInt32BE(sg)
                groupCount += 1
                continue
            }

            var runs: [Fmt12Run] = []
            for cp in sc...ec {
                var gid = sg + (cp - sc)
                if (0x0020...0x024F).contains(cp),
                   let gidU16 = UInt16(exactly: gid),
                   let mapped = hwidMap[gidU16] {
                    gid = UInt32(mapped)
                }
                if let last = runs.last,
                   cp == last.endChar + 1,
                   gid == last.startGID + (cp - last.startChar) {
                    runs[runs.count - 1].endChar = cp
                } else {
                    runs.append(Fmt12Run(startChar: cp, endChar: cp, startGID: gid))
                }
            }
            for run in runs {
                groupsData.appendUInt32BE(run.startChar)
                groupsData.appendUInt32BE(run.endChar)
                groupsData.appendUInt32BE(run.startGID)
                groupCount += 1
            }
        }

        var fmt12 = Data()
        fmt12.appendUInt16BE(12)
        fmt12.appendUInt16BE(0)
        fmt12.appendUInt32BE(UInt32(16 + groupsData.count))
        fmt12.appendUInt32BE(0)
        fmt12.appendUInt32BE(groupCount)
        fmt12.append(groupsData)
        return fmt12
    }

    private static func replaceNameTable(in data: inout Data, entry: TableEntry, newName: Data) -> Bool {
        if newName.count <= entry.length {
            guard entry.offset + entry.length <= data.count else { return false }
            data.replaceSubrange(entry.offset..<(entry.offset + newName.count), with: newName)
            if newName.count < entry.length {
                let padding = Data(count: entry.length - newName.count)
                data.replaceSubrange((entry.offset + newName.count)..<(entry.offset + entry.length), with: padding)
            }
            let updated = TableEntry(
                directoryEntryOffset: entry.directoryEntryOffset,
                offset: entry.offset,
                length: newName.count
            )
            return data.writeUInt32BE(UInt32(newName.count), at: entry.directoryEntryOffset + 12)
                && writeChecksum(in: &data, entry: updated)
        }

        let rem = data.count % 4
        if rem != 0 {
            data.append(Data(count: 4 - rem))
        }
        let appendedOffset = data.count
        data.append(newName)
        let updated = TableEntry(
            directoryEntryOffset: entry.directoryEntryOffset,
            offset: appendedOffset,
            length: newName.count
        )
        return data.writeUInt32BE(UInt32(appendedOffset), at: entry.directoryEntryOffset + 8)
            && data.writeUInt32BE(UInt32(newName.count), at: entry.directoryEntryOffset + 12)
            && writeChecksum(in: &data, entry: updated)
    }

    private static func writeChecksum(in data: inout Data, entry: TableEntry) -> Bool {
        let checksum = calculateTableChecksum(data, offset: entry.offset, length: entry.length)
        return data.writeUInt32BE(checksum, at: entry.directoryEntryOffset + 4)
    }

    static func calculateTableChecksum(_ data: Data, offset: Int, length: Int) -> UInt32 {
        var total: UInt32 = 0
        let end = min(offset + length, data.count)
        var pos = offset
        while pos + 4 <= end {
            if let word = data.readUInt32BE(at: pos) {
                total = total &+ word
            }
            pos += 4
        }
        if pos < end {
            var tail: UInt32 = 0
            for shiftIndex in 0..<(end - pos) {
                tail |= UInt32(data[pos + shiftIndex]) << ((3 - shiftIndex) * 8)
            }
            total = total &+ tail
        }
        return total
    }

    private static func buildNameTable(
        family: String,
        subfamily: String,
        fullName: String,
        postScriptName: String
    ) -> Data {
        let fields: [(UInt16, String)] = [
            (1, family),
            (2, subfamily),
            (3, postScriptName),
            (4, fullName),
            (5, "Version 2.0"),
            (6, postScriptName)
        ]

        var records: [NameRecordEntry] = []
        for (nameID, text) in fields {
            if let ascii = text.data(using: .ascii) {
                records.append(NameRecordEntry(
                    platformID: 1, encodingID: 0, languageID: 0, nameID: nameID, payload: ascii
                ))
            }
        }
        let windowsLocales: [UInt16] = [0x0404, 0x0409, 0x0411, 0x0804]
        for lid in windowsLocales {
            for (nameID, text) in fields {
                if let utf16 = text.data(using: .utf16BigEndian) {
                    records.append(NameRecordEntry(
                        platformID: 3, encodingID: 1, languageID: lid, nameID: nameID, payload: utf16
                    ))
                }
            }
        }

        records.sort { lhs, rhs in
            (lhs.platformID, lhs.encodingID, lhs.languageID, lhs.nameID)
                < (rhs.platformID, rhs.encodingID, rhs.languageID, rhs.nameID)
        }

        let count = records.count
        let stringOffset = 6 + count * 12
        var header = Data()
        header.appendUInt16BE(0)
        header.appendUInt16BE(UInt16(count))
        header.appendUInt16BE(UInt16(stringOffset))

        var storage = Data()
        for record in records {
            header.appendUInt16BE(record.platformID)
            header.appendUInt16BE(record.encodingID)
            header.appendUInt16BE(record.languageID)
            header.appendUInt16BE(record.nameID)
            header.appendUInt16BE(UInt16(record.payload.count))
            header.appendUInt16BE(UInt16(storage.count))
            storage.append(record.payload)
        }
        header.append(storage)
        return header
    }
}

private extension Data {
    func readUInt16BE(at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= count else { return nil }
        return (UInt16(self[offset]) << 8) | UInt16(self[offset + 1])
    }

    func readInt16BE(at offset: Int) -> Int16? {
        guard let raw = readUInt16BE(at: offset) else { return nil }
        return Int16(bitPattern: raw)
    }

    func readUInt32BE(at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= count else { return nil }
        return (UInt32(self[offset]) << 24)
            | (UInt32(self[offset + 1]) << 16)
            | (UInt32(self[offset + 2]) << 8)
            | UInt32(self[offset + 3])
    }

    @discardableResult
    mutating func writeUInt16BE(_ value: UInt16, at offset: Int) -> Bool {
        guard offset >= 0, offset + 2 <= count else { return false }
        self[offset] = UInt8((value >> 8) & 0xFF)
        self[offset + 1] = UInt8(value & 0xFF)
        return true
    }

    @discardableResult
    mutating func writeInt16BE(_ value: Int16, at offset: Int) -> Bool {
        writeUInt16BE(UInt16(bitPattern: value), at: offset)
    }

    @discardableResult
    mutating func writeUInt32BE(_ value: UInt32, at offset: Int) -> Bool {
        guard offset >= 0, offset + 4 <= count else { return false }
        self[offset] = UInt8((value >> 24) & 0xFF)
        self[offset + 1] = UInt8((value >> 16) & 0xFF)
        self[offset + 2] = UInt8((value >> 8) & 0xFF)
        self[offset + 3] = UInt8(value & 0xFF)
        return true
    }

    mutating func appendUInt16BE(_ value: UInt16) {
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    mutating func appendUInt32BE(_ value: UInt32) {
        append(UInt8((value >> 24) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }
}

// swiftlint:enable file_length type_body_length
