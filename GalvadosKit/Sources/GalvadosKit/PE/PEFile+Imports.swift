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
        let layout: (directoryStart: UInt64, thunkWidth: UInt64)
        switch header.magic {
        case .pe32: layout = (96, 4)
        case .pe32Plus: layout = (112, 8)
        default: throw PEError.invalidPEFile
        }
        let directoryStart = layout.directoryStart
        guard header.numberOfRvaAndSizes > 1 else { return StaticImports() }
        guard UInt64(coffFileHeader.sizeOfOptionalHeader) >= directoryStart + 16,
              let peOffset = handle.extract(UInt32.self, offset: 0x3c) else { throw PEError.invalidPEFile }
        let entry = UInt64(peOffset) + 24 + directoryStart + 8
        guard let rva = handle.extract(UInt32.self, offset: entry),
              let size = handle.extract(UInt32.self, offset: entry + 4) else { throw PEError.invalidPEFile }
        if rva == 0 && size == 0 { return StaticImports() }

        guard rva != 0, size >= 20, let table = importFileRange(at: rva) else { throw PEError.invalidPEFile }
        let rawCount = UInt64(size) / 20
        let availableCount = table.length / 20
        guard rawCount > 0, availableCount > 0 else { throw PEError.invalidPEFile }
        // 某些旧版链接器（如 Delphi/Borland）会把整段 .idata 节长度填入导入表 Size，不能直接拒绝大 Size
        let maxDescriptors = min(rawCount, availableCount, 512)
        var imports = StaticImports()
        for index in 0..<maxDescriptors {
            try handle.seek(toOffset: table.offset + index * 20)
            guard let descriptor = try handle.read(upToCount: 20), descriptor.count == 20 else {
                throw PEError.invalidPEFile
            }
            if descriptor.allSatisfy({ $0 == 0 }) { return imports }
            let nameRVA = descriptor.withUnsafeBytes { bytes in
                UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 12, as: UInt32.self))
            }
            guard let dll = try importName(at: nameRVA, skipping: 0, from: handle)?.lowercased() else {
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

    private func importName(at rva: UInt32, skipping prefix: UInt64, from handle: FileHandle) throws -> String? {
        guard let range = importFileRange(at: rva), range.length > prefix else { return nil }
        try handle.seek(toOffset: range.offset + prefix)
        guard let bytes = try handle.read(upToCount: Int(min(range.length - prefix, 260))),
              let terminator = bytes.firstIndex(of: 0), terminator > bytes.startIndex else { return nil }
        return String(data: bytes[..<terminator], encoding: .ascii)
    }

    private func importFileRange(at rva: UInt32) -> (offset: UInt64, length: UInt64)? {
        guard rva != 0 else { return nil }
        for section in sections where rva >= section.virtualAddress {
            let delta = rva - section.virtualAddress
            let span = max(section.virtualSize, section.sizeOfRawData)
            if delta < span, delta < section.sizeOfRawData {
                return (UInt64(section.pointerToRawData) + UInt64(delta), UInt64(section.sizeOfRawData - delta))
            }
        }
        return nil
    }
}
