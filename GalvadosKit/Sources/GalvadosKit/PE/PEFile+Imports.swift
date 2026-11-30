import Foundation

extension PEFile {
    struct StaticImports {
        var dllNames = Set<String>()
        var hasGDIDrawing = false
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
        let (directoryStart, thunkWidth) = layout
        guard header.numberOfRvaAndSizes > 1 else { return StaticImports() }
        guard UInt64(coffFileHeader.sizeOfOptionalHeader) >= directoryStart + 16,
              let peOffset = handle.extract(UInt32.self, offset: 0x3c) else { throw PEError.invalidPEFile }
        let entry = UInt64(peOffset) + 24 + directoryStart + 8
        guard let rva = handle.extract(UInt32.self, offset: entry),
              let size = handle.extract(UInt32.self, offset: entry + 4) else { throw PEError.invalidPEFile }
        if rva == 0 && size == 0 { return StaticImports() }

        guard rva != 0, size >= 20, let table = importFileRange(at: rva) else { throw PEError.invalidPEFile }
        let count = UInt64(size) / 20
        guard count <= 512, count <= table.length / 20 else { throw PEError.invalidPEFile }
        var imports = StaticImports()
        for index in 0..<count {
            try handle.seek(toOffset: table.offset + index * 20)
            guard let descriptor = try handle.read(upToCount: 20), descriptor.count == 20 else {
                throw PEError.invalidPEFile
            }
            if descriptor.allSatisfy({ $0 == 0 }) { return imports }
            let (lookupRVA, timestamp, nameRVA, addressRVA) = descriptor.withUnsafeBytes { bytes in
                (UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 0, as: UInt32.self)),
                 UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self)),
                 UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 12, as: UInt32.self)),
                 UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 16, as: UInt32.self)))
            }
            guard let dll = try importName(at: nameRVA, skipping: 0, from: handle)?.lowercased() else {
                throw PEError.invalidPEFile
            }
            imports.dllNames.insert(dll)
            if dll == "gdi32.dll", !imports.hasGDIDrawing, lookupRVA != 0 || timestamp == 0 {
                imports.hasGDIDrawing = (try? hasDrawingImport(
                    at: lookupRVA == 0 ? addressRVA : lookupRVA, width: thunkWidth, from: handle
                )) ?? false
            }
        }
        throw PEError.invalidPEFile
    }

    private func hasDrawingImport(at rva: UInt32, width: UInt64, from handle: FileHandle) throws -> Bool {
        guard let table = importFileRange(at: rva) else { return false }
        let drawing: Set<String> = ["BitBlt", "StretchBlt", "StretchDIBits", "SetDIBitsToDevice", "PatBlt"]
        let ordinalFlag: UInt64 = 1 << (width * 8 - 1)
        var match = false
        guard table.length / width <= 4_096 else { return false }
        for index in 0..<(table.length / width) {
            let offset = table.offset + index * width
            let thunk: UInt64? = if width == 4 {
                handle.extract(UInt32.self, offset: offset).map { UInt64(UInt32(littleEndian: $0)) }
            } else {
                handle.extract(UInt64.self, offset: offset).map { UInt64(littleEndian: $0) }
            }
            guard let thunk else { return false }
            if thunk == 0 { return match }
            if thunk & ordinalFlag != 0 { continue }
            // Import-by-name entries start with a two-byte hint. A bound address is not an RVA.
            guard let nameRVA = UInt32(exactly: thunk),
                  let name = try importName(at: nameRVA, skipping: 2, from: handle) else { return false }
            if drawing.contains(name) { match = true }
        }
        return false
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
            if delta < section.sizeOfRawData {
                return (UInt64(section.pointerToRawData) + UInt64(delta), UInt64(section.sizeOfRawData - delta))
            }
        }
        return nil
    }
}
