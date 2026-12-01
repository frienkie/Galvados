//
//  WhiskyWineInstallView.swift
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

import SwiftUI
import GalvadosKit

struct WhiskyWineInstallView: View {
    @State var installing: Bool = true
    @State var installError: String?
    @Binding var path: [SetupStage]
    @Binding var showSetup: Bool

    var body: some View {
        VStack {
            VStack {
                Text("setup.whiskywine.install")
                    .font(.title)
                    .fontWeight(.bold)
                Text("setup.whiskywine.install.subtitle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if let installError {
                    Text(installError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 4)
                }
                Spacer()
                if installing {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .frame(width: 80)
                } else if installError != nil {
                    Image(systemName: "exclamationmark.triangle")
                        .resizable()
                        .frame(width: 80, height: 80)
                        .foregroundStyle(.yellow)
                    HStack(spacing: 12) {
                        Button("create.cancel") {
                            showSetup = false
                        }
                        .keyboardShortcut(.cancelAction)
                        Button("setup.retry") {
                            startInstall()
                        }
                        .keyboardShortcut(.defaultAction)
                    }
                } else {
                    Image(systemName: "checkmark.circle")
                        .resizable()
                        .frame(width: 80, height: 80)
                        .foregroundStyle(.green)
                }
                Spacer()
            }
            Spacer()
        }
        .frame(width: 400, height: 200)
        .onAppear {
            startInstall()
        }
    }

    func startInstall() {
        installing = true
        installError = nil

        Task.detached {
            do {
                try WhiskyWineInstaller.installFromBundle()
                await MainActor.run {
                    installing = false
                }
                try? await Task.sleep(for: .seconds(2))
                await proceed()
            } catch {
                // Surface the cause instead of silently finishing, so a
                // failed runtime install can't leave bottle creation
                // failing with no explanation.
                let message = error.localizedDescription
                await MainActor.run {
                    installError = message
                    installing = false
                }
            }
        }
    }

    @MainActor
    func proceed() {
        showSetup = false
    }
}
