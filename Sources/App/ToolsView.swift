// SPDX-License-Identifier: GPL-3.0-only
//
//  ToolsView.swift
//  The Tools home: one row per tool.
//

import SwiftUI

struct ToolsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        List {
            Section(L("Wallet")) {
                NavigationLink {
                    WalletCardTool()
                } label: {
                    ToolRow(icon: "creditcard", tint: .green,
                            title: L("Wallet Card Face"),
                            detail: L("Replace pass artwork"))
                }
            }

            Section(L("System")) {
                NavigationLink {
                    IconThemeTool()
                } label: {
                    ToolRow(icon: "app.badge.checkmark", tint: .pink,
                            title: L("Custom App Icons"),
                            detail: L("Replace icons & auto-hide originals"))
                }
                NavigationLink {
                    BadgeTool()
                } label: {
                    ToolRow(icon: "app.badge", tint: .red,
                            title: L("App Badges"),
                            detail: L("Customize or clear Home Screen red badges"))
                }
                NavigationLink {
                    StatusBarTool()
                } label: {
                    ToolRow(icon: "cellularbars", tint: .blue,
                            title: L("Status Bar"),
                            detail: L("Carrier, battery and bars (dual-SIM)"))
                }
                NavigationLink {
                    SpringBoardTool(domains: [.camera], titleKey: "Camera")
                } label: {
                    ToolRow(icon: "camera.aperture", tint: .teal,
                            title: L("Camera"),
                            detail: L("Hidden camera switches"))
                }
                NavigationLink {
                    SpringBoardTool(domains: [.springboard, .globalPreferences], titleKey: "System Tweaks")
                } label: {
                    ToolRow(icon: "switch.2", tint: .indigo,
                            title: L("System Tweaks"),
                            detail: L("Hidden preference toggles"))
                }
                NavigationLink {
                    CallToneTool()
                } label: {
                    ToolRow(icon: "phone.badge.waveform", tint: .orange,
                            title: L("Call Recording Tones"),
                            detail: L("Silence the disclosure beeps"))
                }
                NavigationLink {
                    PasscodeThemeTool()
                } label: {
                    ToolRow(icon: "number.circle", tint: .cyan,
                            title: L("Passcode Theme"),
                            detail: L("Customize lock screen keypad glyphs"))
                }
            }

            Section {
                Button {
                    model.respring()
                } label: {
                    ToolRow(icon: "arrow.triangle.2.circlepath", tint: .purple,
                            title: L("Refresh SpringBoard"),
                            detail: L("Reload the home screen to apply system changes"))
                }
                NavigationLink {
                    LogView()
                } label: {
                    ToolRow(icon: "text.alignleft", tint: .gray,
                            title: L("Session Log"),
                            detail: L("What each operation did"))
                }
            }
        }
        .navigationTitle(Brand.name)
    }
}

struct ToolRow: View {
    let icon: String
    let tint: Color
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(tint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
