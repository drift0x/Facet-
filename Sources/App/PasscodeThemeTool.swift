// SPDX-License-Identifier: GPL-3.0-only
//
//  PasscodeThemeTool.swift
//  Interactive keypad glyph theming UI.
//

import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// MARK: - View model

@MainActor
final class PasscodeThemeModel: ObservableObject {
    @Published var images: [Int: UIImage] = [:]          // current/custom glyphs
    @Published var pendingImages: [Int: UIImage] = [:]   // staged changes not yet applied
    @Published var busy = false
    @Published var busyTitle = ""
    @Published var log: [String] = []
    @Published var alertMessage: String?
    @Published var suggestRespring = false
    @Published var loaded = false
    @Published var cacheFound = true
    @Published var diagnostics = ""

    private let store = PasscodeThemeStore.shared

    var isDirty: Bool { !pendingImages.isEmpty }

    // MARK: Load

    func load() {
        guard !loaded else { return }
        loaded = true
        refresh()
    }

    func refresh() {
        store.resetCachePath()
        cacheFound = store.cacheDir != nil
        let current = store.currentImages()
        for (d, img) in current where pendingImages[d] == nil { images[d] = img }
        diagnostics = store.diagnostics()
    }

    // MARK: Stage a single key

    func stage(digit: Int, image: UIImage) {
        pendingImages[digit] = image
        images[digit] = image
    }

    // MARK: Apply

    func apply() async {
        guard isDirty else { return }
        busy = true
        busyTitle = L("Applying theme…")
        log = []
        let pending = pendingImages

        do {
            // Backup first if we haven't already
            if !store.hasBackup {
                appendLog("backing up originals…")
                try store.backupCurrentImages(log: { self.appendLog($0) })
            }
            appendLog("writing \(pending.count) glyph(s)…")
            try store.applyImages(pending, log: { self.appendLog($0) })
            pendingImages = [:]
            diagnostics = store.diagnostics()
            appendLog("done ✓")
            busy = false
            alertMessage = L("Theme applied! Refresh SpringBoard to see the changes.")
            suggestRespring = true
        } catch {
            appendLog("error: \(error.localizedDescription)")
            busy = false
            alertMessage = error.localizedDescription
        }
    }

    // MARK: Restore

    func restore() async {
        busy = true
        busyTitle = L("Restoring originals…")
        log = []

        do {
            if store.hasBackup {
                try store.restoreBackup(log: { self.appendLog($0) })
            } else {
                try store.removeTheme(log: { self.appendLog($0) })
            }
            pendingImages = [:]
            images = store.currentImages()
            diagnostics = store.diagnostics()
            busy = false
            alertMessage = L("Original keypad restored. Refresh SpringBoard to see the changes.")
            suggestRespring = true
        } catch {
            appendLog("error: \(error.localizedDescription)")
            busy = false
            alertMessage = error.localizedDescription
        }
    }

    // MARK: Import .passthm

    func importTheme(from url: URL) async {
        busy = true
        busyTitle = L("Importing theme…")
        log = []

        do {
            let imported = try store.importPassthm(at: url, log: { self.appendLog($0) })
            for (digit, img) in imported {
                pendingImages[digit] = img
                images[digit] = img
            }
            busy = false
            if imported.isEmpty {
                alertMessage = L("No compatible keypad images found in the archive.")
            } else {
                alertMessage = L("Imported \(imported.count) glyph(s). Tap Apply to write them.")
            }
        } catch {
            appendLog("error: \(error.localizedDescription)")
            busy = false
            alertMessage = error.localizedDescription
        }
    }

    // MARK: Text/Emoji glyph

    func stageTextGlyph(_ text: String, for digit: Int) {
        let img = store.renderTextGlyph(text, size: store.glyphSize)
        stage(digit: digit, image: img)
    }

    private func appendLog(_ s: String) {
        log.append(s)
    }
}

// MARK: - Main view

struct PasscodeThemeTool: View {
    @StateObject private var model = PasscodeThemeModel()
    @EnvironmentObject private var app: AppModel
    @State private var editingKey: EditingKey?
    @State private var showImporter = false

    var body: some View {
        List {
            Section {
                KeypadPreview(images: model.images, pendingDigits: Set(model.pendingImages.keys)) { digit in
                    editingKey = EditingKey(digit: digit)
                }
                .listRowInsets(EdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16))
                .listRowBackground(Color.clear)
            } header: {
                Text(L("Preview"))
            } footer: {
                Text(L("Tap a key to change its glyph. Changes are staged until you tap Apply."))
            }

            if !model.cacheFound {
                Section {
                    Label {
                        Text(L("Keypad cache not found. Lock your iPhone, swipe up to show the passcode keypad, unlock, then tap Retry."))
                            .font(.subheadline)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    Button(L("Retry")) { model.refresh() }
                }
            }

            Section(L("Theme")) {
                Button {
                    showImporter = true
                } label: {
                    Label(L("Import .passthm Theme"), systemImage: "square.and.arrow.down")
                }
            }

            if model.isDirty {
                Section {
                    HStack {
                        Image(systemName: "paintbrush.pointed")
                            .foregroundStyle(.orange)
                        Text(L("\(model.pendingImages.count) glyph(s) staged"))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                Button(role: .destructive) {
                    Task { await model.restore() }
                } label: {
                    Label(L("Restore Original Keypad"), systemImage: "arrow.uturn.backward")
                }
                .disabled(model.busy)
            }

            Section {
                DisclosureGroup(L("Diagnostics")) {
                    Text(model.diagnostics)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .navigationTitle(L("Passcode Theme"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(L("Apply")) { Task { await model.apply() } }
                    .fontWeight(.semibold)
                    .disabled(model.busy || !model.isDirty)
            }
        }
        .task { model.load() }
        .overlay { if model.busy { BusyOverlay(title: model.busyTitle, log: model.log) } }
        .animation(.easeInOut(duration: 0.18), value: model.busy)
        .sheet(item: $editingKey) { item in
            KeyEditorSheet(digit: item.digit, model: model)
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [
                UTType(filenameExtension: "passthm") ?? .zip,
                .zip,
            ],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                Task { await model.importTheme(from: url) }
            }
        }
        .alert(Brand.name, isPresented: Binding(
            get: { model.alertMessage != nil },
            set: { if !$0 { model.alertMessage = nil; model.suggestRespring = false } }
        )) {
            if model.suggestRespring {
                Button(L("Refresh SpringBoard")) { model.alertMessage = nil; model.suggestRespring = false; app.respring() }
                Button(L("Later"), role: .cancel) { model.alertMessage = nil; model.suggestRespring = false }
            } else {
                Button(L("OK")) { model.alertMessage = nil }
            }
        } message: {
            Text(model.alertMessage ?? "")
        }
    }
}

// MARK: - Int: Identifiable for sheet binding

struct EditingKey: Identifiable {
    let digit: Int
    var id: Int { digit }
}

// MARK: - Keypad preview grid

private struct KeypadPreview: View {
    let images: [Int: UIImage]
    let pendingDigits: Set<Int>
    let onTap: (Int) -> Void

    var body: some View {
        VStack(spacing: 14) {
            ForEach(PasscodeKeypad.gridOrder, id: \.self) { row in
                HStack(spacing: 20) {
                    ForEach(row, id: \.self) { digit in
                        KeyButton(digit: digit, image: images[digit], isPending: pendingDigits.contains(digit)) {
                            onTap(digit)
                        }
                    }
                }
            }
            // Bottom row: 0 centered
            HStack(spacing: 20) {
                Color.clear.frame(width: 72, height: 72)
                KeyButton(digit: 0, image: images[0], isPending: pendingDigits.contains(0)) {
                    onTap(0)
                }
                Color.clear.frame(width: 72, height: 72)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

private struct KeyButton: View {
    let digit: Int
    let image: UIImage?
    let isPending: Bool
    let action: () -> Void

    private var key: PasscodeKey? { PasscodeKeypad.key(for: digit) }

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(.ultraThinMaterial)
                    .frame(width: 72, height: 72)

                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 56, height: 56)
                        .clipShape(Circle())
                } else {
                    // Default: show digit + letters
                    VStack(spacing: 1) {
                        Text("\(digit)")
                            .font(.title2.weight(.medium))
                            .foregroundStyle(.primary)
                        if let k = key, !k.letters.isEmpty {
                            Text(k.letters)
                                .font(.system(size: 8, weight: .medium))
                                .tracking(2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // Modified badge
                if isPending {
                    Circle()
                        .fill(.orange)
                        .frame(width: 10, height: 10)
                        .offset(x: 28, y: -28)
                }
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Per-key editor sheet

private struct KeyEditorSheet: View {
    let digit: Int
    @ObservedObject var model: PasscodeThemeModel
    @Environment(\.dismiss) private var dismiss

    @State private var selectedItem: PhotosPickerItem?
    @State private var emojiText = ""
    @State private var showEmojiField = false

    private var key: PasscodeKey? { PasscodeKeypad.key(for: digit) }

    var body: some View {
        NavigationStack {
            List {
                // Current preview
                Section {
                    HStack {
                        Spacer()
                        ZStack {
                            Circle()
                                .fill(.ultraThinMaterial)
                                .frame(width: 100, height: 100)
                            if let img = model.images[digit] {
                                Image(uiImage: img)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .frame(width: 80, height: 80)
                                    .clipShape(Circle())
                            } else {
                                Text("\(digit)")
                                    .font(.system(size: 36, weight: .medium))
                            }
                        }
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                } header: {
                    Text(L("Key \(digit)"))
                }

                // Actions
                Section {
                    PhotosPicker(selection: $selectedItem, matching: .images) {
                        Label(L("Choose from Photos"), systemImage: "photo.on.rectangle")
                    }

                    Button {
                        showEmojiField = true
                    } label: {
                        Label(L("Use Emoji or Text"), systemImage: "face.smiling")
                    }

                    if showEmojiField {
                        HStack {
                            TextField(L("Emoji or text"), text: $emojiText)
                                .textFieldStyle(.roundedBorder)
                            Button(L("Set")) {
                                guard !emojiText.isEmpty else { return }
                                model.stageTextGlyph(emojiText, for: digit)
                                showEmojiField = false
                                emojiText = ""
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                }

                // Reset single key
                if model.pendingImages[digit] != nil {
                    Section {
                        Button(role: .destructive) {
                            model.pendingImages.removeValue(forKey: digit)
                            // Reload original
                            if let k = PasscodeKeypad.key(for: digit), let original = PasscodeThemeStore.shared.currentImage(for: k) {
                                model.images[digit] = original
                            } else {
                                model.images.removeValue(forKey: digit)
                            }
                        } label: {
                            Label(L("Reset This Key"), systemImage: "arrow.uturn.backward")
                        }
                    }
                }
            }
            .navigationTitle(L("Edit Key \(digit)"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("Done")) { dismiss() }
                }
            }
            .onChange(of: selectedItem) { item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let img = UIImage(data: data) {
                        model.stage(digit: digit, image: img)
                    }
                }
            }
        }
    }
}
