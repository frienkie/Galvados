//
//  PinAddView.swift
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

struct PinAddView: View {
    let bottle: Bottle
    var onFilePicked: (URL) -> Void

    @State private var isHovering = false

    /// 新增游戏文件选择框默认打开 macOS 系统的“下载”目录
    static var defaultGamePickerDirectory: URL? {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    }

    /// 直接弹出系统文件选择框以选择游戏可执行文件
    @MainActor
    static func pickExecutableFile(
        defaultDirectory: URL? = PinAddView.defaultGamePickerDirectory,
        onPicked: @escaping (URL) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.allowedContentTypes = [
            UTType.exe,
            UTType(exportedAs: "com.microsoft.msi-installer"),
            UTType(exportedAs: "com.microsoft.bat")
        ]
        if let defaultDirectory {
            panel.directoryURL = defaultDirectory
        }
        panel.begin { result in
            if result == .OK, let url = panel.urls.first {
                onPicked(url)
            }
        }
    }

    var body: some View {
        Button {
            Self.pickExecutableFile(onPicked: onFilePicked)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(
                        isHovering ? Color.accentColor : Color.secondary.opacity(0.35),
                        style: StrokeStyle(lineWidth: 2, dash: [7, 5])
                    )
                    .background(
                        RoundedRectangle(cornerRadius: 12)
                            .fill(isHovering ? Color.accentColor.opacity(0.08) : Color.secondary.opacity(0.05))
                    )
                    .aspectRatio(3.0 / 4.0, contentMode: .fit)
                    .overlay {
                        VStack(spacing: 10) {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 32))
                                .foregroundStyle(isHovering ? Color.accentColor : Color.secondary)
                            Text("library.addGame")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(isHovering ? Color.accentColor : Color.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 8)
                        }
                    }

                // 占位文本保持与游戏海报卡片底部高度对齐
                Text("pin.help")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .center)
                Text(" ")
                    .font(.caption2)
            }
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovering ? 1.02 : 1.0)
        .animation(.easeOut(duration: 0.15), value: isHovering)
        .onHover { hovering in
            isHovering = hovering
        }
    }
}
