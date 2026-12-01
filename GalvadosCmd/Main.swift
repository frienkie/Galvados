//
//  Main.swift
//  WhiskyCmd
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
import GalvadosKit
import SwiftyTextTable
import SemanticVersion
import ArgumentParser

@main
struct Galvados: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "galvados",
        abstract: "A CLI interface for Galvados.",
        subcommands: [List.self,
                      Create.self,
                      Add.self,
                      Delete.self,
                      Remove.self,
                      Run.self,
                      LaunchProgram.self,
                      Shellenv.self])
}

extension Galvados {
    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List existing bottles.")

        mutating func run() throws {
            var bottlesList = BottleData()
            let bottles = bottlesList.loadBottles()

            let nameCol = TextTableColumn(header: "Name")
            let winVerCol = TextTableColumn(header: "Windows Version")
            let pathCol = TextTableColumn(header: "Path")

            var table = TextTable(columns: [nameCol, winVerCol, pathCol])
            for bottle in bottles {
                table.addRow(values: [bottle.settings.name,
                                      bottle.settings.windowsVersion.pretty(),
                                      bottle.url.prettyPath()])
            }

            print(table.render())
        }
    }

    struct Create: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Create a new bottle.")

        @Argument var name: String

        mutating func run() throws {
            let bottleURL = BottleData.defaultBottleDir.appending(path: UUID().uuidString)

            do {
                try FileManager.default.createDirectory(atPath: bottleURL.path(percentEncoded: false),
                                                        withIntermediateDirectories: true)
                let bottle = Bottle(bottleUrl: bottleURL, inFlight: true)
                bottle.settings.windowsVersion = .win10
                bottle.settings.name = name
                bottle.settings.wineVersion = SemanticVersion(0, 0, 0)
                // 由于 inFlight 期间 Bottle.settings 不会写入磁盘，这里主动落盘 Metadata.plist 并持久化容器路径
                let metadataURL = bottleURL.appending(path: "Metadata").appendingPathExtension("plist")
                try bottle.settings.encode(to: metadataURL)

                var bottlesList = BottleData()
                guard bottlesList.registerBottlePath(bottleURL) else {
                    throw ValidationError("Failed to register created bottle.")
                }
                print("Created new bottle \"\(name)\".")
            } catch {
                try? FileManager.default.removeItem(at: bottleURL)
                throw ValidationError("\(error)")
            }
        }
    }

    struct Add: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Add an existing bottle.")

        @Argument var path: String

        mutating func run() throws {
            let bottleURL = URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL
            let metadataURL = bottleURL.appending(path: "Metadata").appendingPathExtension("plist")
            guard FileManager.default.fileExists(atPath: metadataURL.path(percentEncoded: false)) else {
                throw ValidationError("Bottle metadata not found at \"\(bottleURL.path(percentEncoded: false))\".")
            }
            let settings = try BottleSettings.decode(from: metadataURL)
            var bottlesList = BottleData()
            guard bottlesList.registerBottlePath(bottleURL) else {
                throw ValidationError("Failed to register bottle path.")
            }
            print("Bottle \"\(settings.name)\" added.")
        }
    }

    struct Delete: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete an existing bottle from disk.")

        @Argument var name: String

        mutating func run() throws {
            var bottlesList = BottleData()
            let bottles = bottlesList.loadBottles()

            // 先删除磁盘目录再从清单移除，避免磁盘删除失败后清单失去追踪
            let bottleToRemove = bottles.first(where: { $0.settings.name == name })
            if let bottleToRemove = bottleToRemove {
                do {
                    try FileManager.default.removeItem(at: bottleToRemove.url)
                    bottlesList.paths.removeAll(where: { $0 == bottleToRemove.url })
                    print("Deleted \"\(name)\".")
                } catch {
                    throw ValidationError("\(error)")
                }
            } else {
                throw ValidationError("No bottle called \"\(name)\" found.")
            }
        }
    }

    struct Remove: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Remove an existing bottle from Galvados.",
                                                        discussion: "This will not remove the bottle from disk.")

        @Argument var name: String

        mutating func run() throws {
            var bottlesList = BottleData()
            let bottles = bottlesList.loadBottles()

            let bottleToRemove = bottles.first(where: { $0.settings.name == name })
            if let bottleToRemove = bottleToRemove {
                bottlesList.paths.removeAll(where: { $0 == bottleToRemove.url })
                print("Removed \"\(name)\".")
            } else {
                throw ValidationError("No bottle called \"\(name)\" found.")
            }
        }
    }

    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Run a program with Galvados.")

        @Argument var bottleName: String
        @Argument var path: String
        @Argument(parsing: .captureForPassthrough) var args: [String] = []

        func run() async throws {
            var bottlesList = BottleData()
            let bottles = bottlesList.loadBottles()

            guard let bottle = bottles.first(where: { $0.settings.name == bottleName }) else {
                throw ValidationError("A bottle with that name doesn't exist.")
            }

            let url = URL(filePath: path)
            let program = Program(url: url, bottle: bottle)
            let arguments = args.first == "--" ? Array(args.dropFirst()) : args
            try await Wine.runProgram(
                at: url,
                args: arguments,
                bottle: bottle,
                environment: program.generateEnvironment()
            )
        }
    }

    struct LaunchProgram: AsyncParsableCommand {
        static let configuration = CommandConfiguration(shouldDisplay: false)

        @Argument var bottlePath: String
        @Argument var programPath: String
        @Argument var encodedEnvironment: String
        @Argument(parsing: .captureForPassthrough) var args: [String] = []

        func run() async throws {
            guard let data = Data(base64Encoded: encodedEnvironment) else {
                throw ValidationError("Invalid program environment.")
            }
            let environment = try JSONDecoder().decode([String: String].self, from: data)
            let bottleURL = URL(filePath: bottlePath, directoryHint: .isDirectory)
            guard FileManager.default.fileExists(atPath: bottleURL.appending(path: "Metadata.plist").path) else {
                throw ValidationError("The Galvados bottle could not be found.")
            }
            let bottle = Bottle(bottleUrl: bottleURL, isAvailable: true)
            let program = URL(filePath: programPath)
            let arguments = args.first == "--" ? Array(args.dropFirst()) : args
            if program.pathExtension.lowercased() == "bat", arguments.isEmpty, environment.isEmpty {
                try await Wine.runBatchFile(url: program, bottle: bottle)
            } else {
                try await Wine.runProgram(at: program, args: arguments, bottle: bottle, environment: environment)
            }
        }
    }

    struct Shellenv: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Prints export statements for a Bottle for eval.")

        @Argument var bottleName: String

        mutating func run() throws {
            var bottlesList = BottleData()
            let bottles = bottlesList.loadBottles()

            guard let bottle = bottles.first(where: { $0.settings.name == bottleName }) else {
                throw ValidationError("A bottle with that name doesn't exist.")
            }

            let envCmd = Wine.generateTerminalEnvironmentCommand(bottle: bottle)
            print(envCmd)

        }
    }
}
