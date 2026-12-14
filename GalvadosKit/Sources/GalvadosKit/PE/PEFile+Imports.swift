import Foundation

extension PEFile {
    struct StaticImports {
        var dllNames = Set<String>()
    }

    /// Reads the static import table only. Dynamically loaded DLLs cannot be inferred from it.
    func staticImports() throws -> StaticImports {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        guard let header = optionalHeader else { throw PEError.invalidPEFile }
        let directoryStart: UInt64
        switch header.magic {
        case .pe32: directoryStart = 96
        case .pe32Plus: directoryStart = 112
        default: throw PEError.invalidPEFile
        }
        guard header.numberOfRvaAndSizes > 1 else { return StaticImports() }
        guard UInt64(coffFileHeader.sizeOfOptionalHeader) >= directoryStart + 16 else { throw PEError.invalidPEFile }
        let entry = UInt64(peOffset) + 24 + directoryStart + 8
        guard let directoryEntry = handle.readBytes(atOffset: entry, count: 8),
              directoryEntry.count == 8,
              let rva = directoryEntry.readLE(UInt32.self, at: 0),
              let size = directoryEntry.readLE(UInt32.self, at: 4) else {
            throw PEError.invalidPEFile
        }
        if rva == 0 && size == 0 { return StaticImports() }

        guard rva != 0, size >= 20, let table = importFileRange(at: rva) else { throw PEError.invalidPEFile }
        let rawCount = UInt64(size) / 20
        let availableCount = table.length / 20
        guard rawCount > 0, availableCount > 0 else { throw PEError.invalidPEFile }
        // 某些旧版链接器（如 Delphi/Borland）会把整段 .idata 节长度填入导入表 Size，不能直接拒绝大 Size
        let maxDescriptors = Int(min(rawCount, availableCount, 512))
        let descriptorsData = handle.readBytes(atOffset: table.offset, count: maxDescriptors * 20) ?? Data()
        var imports = StaticImports()
        for index in 0..<maxDescriptors {
            let chunkStart = index * 20
            guard chunkStart + 20 <= descriptorsData.count else { throw PEError.invalidPEFile }
            let descriptorStart = descriptorsData.startIndex + chunkStart
            let descriptor = descriptorsData[descriptorStart..<(descriptorStart + 20)]
            if descriptor.allSatisfy({ $0 == 0 }) { return imports }
            guard let nameRVA = descriptorsData.readLE(UInt32.self, at: chunkStart + 12),
                  let dll = try importName(at: nameRVA, from: handle)?.lowercased() else {
                throw PEError.invalidPEFile
            }
            imports.dllNames.insert(dll)
        }
        // 部分链接器仅统计非空描述符字节数而未计入末尾全零项，正常读满声明数量时视为有效结束
        if rawCount <= 512 && rawCount <= availableCount {
            return imports
        }
        throw PEError.invalidPEFile
    }

    private func importName(at rva: UInt32, from handle: FileHandle) throws -> String? {
        guard let range = importFileRange(at: rva), range.length > 0 else { return nil }
        try handle.seek(toOffset: range.offset)
        guard let bytes = try handle.read(upToCount: Int(min(range.length, 260))),
              let terminator = bytes.firstIndex(of: 0), terminator > bytes.startIndex else { return nil }
        return String(data: bytes[..<terminator], encoding: .ascii)
    }

    private func importFileRange(at rva: UInt32) -> (offset: UInt64, length: UInt64)? {
        guard rva != 0 else { return nil }
        for section in sections where rva >= section.virtualAddress {
            let delta = rva - section.virtualAddress
            if delta < section.sizeOfRawData {
                return (UInt64(section.pointerToRawData) + UInt64(delta), UInt64(section.sizeOfRawData - delta))
            }
        }
        return nil
    }
}
