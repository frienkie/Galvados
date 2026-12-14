//
//  URL+Extensions.swift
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

import CryptoKit
import Foundation

extension String {
    /// 去除首尾空白，若为空字符串则返回 `nil`
    public var trimmedNonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 计算字符串的 UTF-8 SHA-256 小写十六进制摘要
    public var sha256Hex: String {
        Data(utf8).sha256Hex
    }

    /// 使用 POSIX 单引号转义字符串，供传递给 shell 命令使用
    public var shellSingleQuoted: String {
        "'" + replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 转义 AppleScript 双引号字符串字面量中的特殊字符
    public var appleScriptEscaped: String {
        replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    /// 构造在 Terminal 中执行当前 shell 命令的 AppleScript，防止冷启动时重复弹出空白窗口
    public var terminalAppleScript: String {
        let escaped = appleScriptEscaped
        return """
        set wasRunning to application "Terminal" is running
        tell application "Terminal"
            if not wasRunning and (count of windows) > 0 then
                do script "\(escaped)" in window 1
            else
                do script "\(escaped)"
            end if
            activate
        end tell
        """
    }
}

extension URL {
    public func prettyPath() -> String {
        var prettyPath = path(percentEncoded: false)
        prettyPath = prettyPath
            .replacingOccurrences(of: Bundle.main.bundleIdentifier ?? Bundle.galvadosBundleIdentifier, with: "Galvados")
            .replacingOccurrences(of: "/Users/\(NSUserName())", with: "~")
        return prettyPath
    }

    // NOT to be used for logic only as UI decoration
    public func prettyPath(_ bottle: Bottle) -> String {
        var prettyPath = path(percentEncoded: false)
        prettyPath = prettyPath
            .replacingOccurrences(of: bottle.url.path(percentEncoded: false), with: "")
            .replacingOccurrences(of: "/drive_c/", with: "C:\\")
            .replacingOccurrences(of: "/", with: "\\")
        return prettyPath
    }

    // There is probably a better way to do this
    public func updateParentBottle(old: URL, new: URL) -> URL {
        let originalPath = path(percentEncoded: false)

        var oldBottlePath = old.path(percentEncoded: false)
        if oldBottlePath.last != "/" {
            oldBottlePath += "/"
        }

        var newBottlePath = new.path(percentEncoded: false)
        if newBottlePath.last != "/" {
            newBottlePath += "/"
        }

        let newPath = originalPath.replacingOccurrences(of: oldBottlePath,
                                                        with: newBottlePath)
        return URL(filePath: newPath)
    }
}

extension Optional where Wrapped == String {
    /// 去除首尾空白，若为 `nil` 或空字符串则返回 `nil`
    public var trimmedNonEmpty: String? {
        self?.trimmedNonEmpty
    }
}

extension Data {
    private static let sha256HexDigits = Array("0123456789abcdef".utf8)

    /// 计算数据的 SHA-256 小写十六进制摘要
    public var sha256Hex: String {
        let digest = SHA256.hash(data: self)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(Self.sha256HexDigits[Int(byte >> 4)])
            bytes.append(Self.sha256HexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

extension URL: @retroactive Identifiable {
    public var id: URL { self }
}
