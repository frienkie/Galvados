//
//  BitmapInfo.swift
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
import AppKit

public struct BitmapInfoHeader: Hashable {
    public let size: UInt32
    public let width: Int32
    public let height: Int32
    public let planes: UInt16
    public let bitCount: UInt16
    public let compression: BitmapCompression
    public let sizeImage: UInt32
    public let xPelsPerMeter: Int32
    public let yPelsPerMeter: Int32
    public let clrUsed: UInt32
    public let clrImportant: UInt32

    public let originDirection: BitmapOriginDirection
    public let colorFormat: ColorFormat

    init(handle: FileHandle, offset: UInt64) {
        var offset = offset
        self.size = handle.extract(UInt32.self, offset: offset) ?? 0
        offset += 4
        self.width = handle.extract(Int32.self, offset: offset) ?? 0
        offset += 4
        self.height = handle.extract(Int32.self, offset: offset) ?? 0
        offset += 4
        self.planes = handle.extract(UInt16.self, offset: offset) ?? 0
        offset += 2
        self.bitCount = handle.extract(UInt16.self, offset: offset) ?? 0
        offset += 2
        self.compression = BitmapCompression(rawValue: handle.extract(UInt32.self, offset: offset) ?? 0) ?? .rgb
        offset += 4
        self.sizeImage = handle.extract(UInt32.self, offset: offset) ?? 0
        offset += 4
        self.xPelsPerMeter = handle.extract(Int32.self, offset: offset) ?? 0
        offset += 4
        self.yPelsPerMeter = handle.extract(Int32.self, offset: offset) ?? 0
        offset += 4
        self.clrUsed = handle.extract(UInt32.self, offset: offset) ?? 0
        offset += 4
        self.clrImportant = handle.extract(UInt32.self, offset: offset) ?? 0
        offset += 4

        self.originDirection = self.height < 0 ? .upperLeft : .bottomLeft
        self.colorFormat = ColorFormat(rawValue: bitCount) ?? .unknown
    }

    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func renderBitmap(handle: FileHandle, offset: UInt64) -> NSImage? {
        guard compression == .rgb, width > 0, height != 0 else { return nil }
        let absHeight = Int(abs(Int64(height)))
        let iconHeight = absHeight / 2
        let iconWidth = Int(width)
        guard iconWidth > 0, iconHeight > 0, iconWidth <= 4096, iconHeight <= 4096 else { return nil }

        let bytesPerPixel: Int
        switch colorFormat {
        case .indexed8: bytesPerPixel = 1
        case .sampled16: bytesPerPixel = 2
        case .sampled24: bytesPerPixel = 3
        case .sampled32: bytesPerPixel = 4
        case .indexed1, .indexed4, .unknown:
            return nil
        }

        var offset = offset
        let colorTable: [ColorQuad]
        if colorFormat == .indexed8 {
            let count = clrUsed > 0 ? min(Int(clrUsed), 256) : (1 << Int(bitCount))
            colorTable = buildColorTable(count: count, offset: &offset, handle: handle)
        } else {
            colorTable = []
        }

        // DIB 每行像素数据按 4 字节边界对齐；一次性读取整段像素缓冲以避免逐像素系统调用
        let rawRowBytes = iconWidth * bytesPerPixel
        let strideBytes = (rawRowBytes + 3) & ~3
        let minRequiredBytes = (iconHeight - 1) * strideBytes + rawRowBytes
        let readBytes = strideBytes * iconHeight
        guard (try? handle.seek(toOffset: offset)) != nil,
              let pixelData = try? handle.read(upToCount: readBytes),
              pixelData.count >= minRequiredBytes else {
            return nil
        }

        var pixels = [ColorQuad](
            repeating: ColorQuad(red: 0, green: 0, blue: 0, alpha: 0),
            count: iconWidth * iconHeight
        )
        let baseIndex = pixelData.startIndex
        for row in 0..<iconHeight {
            let targetRow = originDirection == .upperLeft ? row : (iconHeight - 1 - row)
            let rowStart = baseIndex + row * strideBytes
            let destStart = targetRow * iconWidth

            for col in 0..<iconWidth {
                let px = rowStart + col * bytesPerPixel
                switch colorFormat {
                case .indexed8:
                    let index = Int(pixelData[px])
                    if index < colorTable.count {
                        pixels[destStart + col] = colorTable[index]
                    }
                case .sampled16:
                    let sample = UInt16(pixelData[px]) | (UInt16(pixelData[px + 1]) << 8)
                    let blue5 = sample & 0x001F
                    let green5 = (sample & 0x03E0) >> 5
                    let red5 = (sample & 0x7C00) >> 10
                    pixels[destStart + col] = ColorQuad(
                        red: UInt8((red5 << 3) | (red5 >> 2)),
                        green: UInt8((green5 << 3) | (green5 >> 2)),
                        blue: UInt8((blue5 << 3) | (blue5 >> 2)),
                        alpha: 255
                    )
                case .sampled24:
                    pixels[destStart + col] = ColorQuad(
                        red: pixelData[px + 2],
                        green: pixelData[px + 1],
                        blue: pixelData[px],
                        alpha: 255
                    )
                case .sampled32:
                    pixels[destStart + col] = ColorQuad(
                        red: pixelData[px + 2],
                        green: pixelData[px + 1],
                        blue: pixelData[px],
                        alpha: pixelData[px + 3]
                    )
                case .indexed1, .indexed4, .unknown:
                    break
                }
            }
        }

        return constructImage(pixels: pixels, width: iconWidth, height: iconHeight)
    }

    func buildColorTable(count: Int, offset: inout UInt64, handle: FileHandle) -> [ColorQuad] {
        guard count > 0,
              (try? handle.seek(toOffset: offset)) != nil,
              let tableData = try? handle.read(upToCount: count * 4) else {
            return []
        }
        let actualCount = tableData.count / 4
        offset += UInt64(actualCount * 4)

        var colorTable: [ColorQuad] = []
        colorTable.reserveCapacity(actualCount)
        let base = tableData.startIndex
        for idx in 0..<actualCount {
            let entry = base + idx * 4
            let blue = tableData[entry]
            let green = tableData[entry + 1]
            let red = tableData[entry + 2]
            colorTable.append(ColorQuad(
                red: red,
                green: green,
                blue: blue,
                alpha: Int(red) + Int(green) + Int(blue) == 0 ? 0 : 255
            ))
        }
        return colorTable
    }

    func constructImage(pixels: [ColorQuad], width: Int, height: Int) -> NSImage? {
        var pixels = pixels

        if !pixels.isEmpty {
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
            let quadStride = MemoryLayout<ColorQuad>.stride

            if let providerRef = CGDataProvider(data: Data(bytes: &pixels,
                                                           count: pixels.count * quadStride) as CFData) {
                if let cgImg = CGImage(width: width,
                                       height: height,
                                       bitsPerComponent: 8,
                                       bitsPerPixel: 32,
                                       bytesPerRow: width * quadStride,
                                       space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: bitmapInfo,
                                       provider: providerRef,
                                       decode: nil,
                                       shouldInterpolate: true,
                                       intent: .defaultIntent) {
                    return NSImage(cgImage: cgImg, size: .zero)
                }
            }
        }

        return nil
    }
}

public struct ColorQuad {
    var red: UInt8
    var green: UInt8
    var blue: UInt8
    var alpha: UInt8
}

public enum BitmapCompression: UInt32 {
    case rgb = 0x0000
    case rle8 = 0x0001
    case rle4 = 0x0002
    case bitfields = 0x0003
    case jpeg = 0x0004
    case png = 0x0005
    case alphaBitfields = 0x0006
    case cmyk = 0x000B
    case cmykRle8 = 0x000C
    case cmykRle4 = 0x000D
}

public enum BitmapOriginDirection {
    case bottomLeft
    case upperLeft
}

public enum ColorFormat: UInt16 {
    case unknown = 0
    case indexed1 = 1
    case indexed4 = 4
    case indexed8 = 8
    case sampled16 = 16
    case sampled24 = 24
    case sampled32 = 32
}
