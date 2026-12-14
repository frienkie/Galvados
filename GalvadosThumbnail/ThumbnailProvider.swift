//
//  ThumbnailProvider.swift
//  WhiskyThumbnail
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
import QuickLookThumbnailing
import AppKit
import GalvadosKit

class ThumbnailProvider: QLThumbnailProvider {
    private static let galvadosIcon: NSImage? = {
        let bundle = Bundle(for: ThumbnailProvider.self)
        return bundle.image(forResource: "Icon") ?? NSImage(named: NSImage.Name("Icon"))
    }()

    override func provideThumbnail(for request: QLFileThumbnailRequest,
                                   _ handler: @escaping (QLThumbnailReply?, Error?) -> Void) {
        guard request.maximumSize.width > 0, request.maximumSize.height > 0 else {
            handler(nil, nil)
            return
        }

        let thumbnailSize = CGSize(width: request.maximumSize.width,
                                   height: request.maximumSize.height)

        // % of thumbnail occupied by icon
        let iconScaleFactor = 0.9
        let galvadosIconScaleFactor = 0.4

        // AppKit coordinate system origin is in the bottom-left
        // Icon is centered
        let iconFrame = CGRect(x: (request.maximumSize.width - request.maximumSize.width * iconScaleFactor) / 2.0,
                               y: (request.maximumSize.height - request.maximumSize.height * iconScaleFactor) / 2.0,
                               width: request.maximumSize.width * iconScaleFactor,
                               height: request.maximumSize.height * iconScaleFactor)

        // Galvados icon is aligned bottom-right
        let galvadosIconFrame = CGRect(x: request.maximumSize.width - request.maximumSize.width * galvadosIconScaleFactor,
                                       y: 0,
                                       width: request.maximumSize.width * galvadosIconScaleFactor,
                                       height: request.maximumSize.height * galvadosIconScaleFactor)
        do {
            let peFile = try PEFile(url: request.fileURL)
            guard let image = peFile.bestIcon() else {
                handler(nil, nil)
                return
            }

            let reply: QLThumbnailReply = QLThumbnailReply(contextSize: thumbnailSize) { () -> Bool in
                image.draw(in: iconFrame)
                Self.galvadosIcon?.draw(in: galvadosIconFrame, from: .zero, operation: .sourceOver, fraction: 1)
                return true
            }

            handler(reply, nil)
        } catch {
            handler(nil, nil)
        }
    }
}
