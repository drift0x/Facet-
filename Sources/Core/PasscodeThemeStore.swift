// SPDX-License-Identifier: GPL-3.0-only
//
//  PasscodeThemeStore.swift
//  Read, write and restore the system passcode-keypad glyph images.
//
//  The Lock Screen passcode keypad renders digit glyphs from cached PNG files
//  stored under /var/mobile/Library/Caches/TelephonyUI-{N}/. By replacing
//  these PNGs with custom artwork the visual appearance of the keypad changes
//  without altering any functional behavior.
//
//  Facet writes through hotd0g (sandbox-extension or XPC) so it works on
//  stock iOS 16–27 without SparseRestore or BookRestore.
//

import Compression
import Foundation
import UIKit
import UniformTypeIdentifiers

// MARK: - Keypad digit model

/// One key on the passcode keypad (0–9).
struct PasscodeKey: Identifiable {
    let digit: Int
    /// Subtitle letters shown below the digit on the system keypad.
    let letters: String
    /// Cache filename without the locale prefix (e.g. "0—white.png").
    let filenameSuffix: String

    var id: Int { digit }

    /// Full filename as it appears in the TelephonyUI cache for English.
    var filename: String { "en-" + filenameSuffix }
}

enum PasscodeKeypad {
    static let keys: [PasscodeKey] = [
        PasscodeKey(digit: 1, letters: "",        filenameSuffix: "1—white.png"),
        PasscodeKey(digit: 2, letters: "ABC",     filenameSuffix: "2-A B C–white.png"),
        PasscodeKey(digit: 3, letters: "DEF",     filenameSuffix: "3-D E F–white.png"),
        PasscodeKey(digit: 4, letters: "GHI",     filenameSuffix: "4-G H I–white.png"),
        PasscodeKey(digit: 5, letters: "JKL",     filenameSuffix: "5-J K L–white.png"),
        PasscodeKey(digit: 6, letters: "MNO",     filenameSuffix: "6-M N O–white.png"),
        PasscodeKey(digit: 7, letters: "PQRS",    filenameSuffix: "7-P Q R S–white.png"),
        PasscodeKey(digit: 8, letters: "TUV",     filenameSuffix: "8-T U V–white.png"),
        PasscodeKey(digit: 9, letters: "WXYZ",    filenameSuffix: "9-W X Y Z–white.png"),
        PasscodeKey(digit: 0, letters: "",        filenameSuffix: "0—white.png"),
    ]

    /// Standard 3-column layout order: 1-9 in a 3×3 grid, then 0 centered.
    static let gridOrder: [[Int]] = [
        [1, 2, 3],
        [4, 5, 6],
        [7, 8, 9],
    ]

    static func key(for digit: Int) -> PasscodeKey? {
        keys.first { $0.digit == digit }
    }
}

// MARK: - Theme store

enum PasscodeThemeError: LocalizedError {
    case noCache(String)
    case io(String)
    case invalidTheme(String)

    var errorDescription: String? {
        switch self {
        case .noCache(let s):     return L("TelephonyUI cache not found: ") + s
        case .io(let s):          return L("Read/write failed: ") + s
        case .invalidTheme(let s): return L("Invalid theme: ") + s
        }
    }
}

final class PasscodeThemeStore {
    static let shared = PasscodeThemeStore()

    // MARK: - TelephonyUI cache discovery

    /// Finds the TelephonyUI-N cache directory. The version number varies by iOS
    /// release (7 on iOS 12–15, 8 on iOS 16, 9 on iOS 17, 10 on iOS 18+).
    /// We probe from highest to lowest until we find one that exists.
    private static let cacheBase = "/private/var/mobile/Library/Caches"

    private var resolvedCacheDir: String?

    var cacheDir: String? {
        if let dir = resolvedCacheDir { return dir }
        do {
            try Hotd0g.grant(Self.cacheBase)
        } catch {
            FacetLog.shared.append("[passcode] grant Caches failed: \(error.localizedDescription)")
            return nil
        }
        // Probe TelephonyUI-10 down to TelephonyUI-7
        for version in stride(from: 14, through: 7, by: -1) {
            let candidate = Self.cacheBase + "/TelephonyUI-\(version)"
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue {
                resolvedCacheDir = candidate
                FacetLog.shared.append("[passcode] found cache: TelephonyUI-\(version)")
                return candidate
            }
        }
        FacetLog.shared.append("[passcode] no TelephonyUI cache directory found")
        return nil
    }

    /// Invalidate the cached path (e.g. after a restore or on retry).
    func resetCachePath() { resolvedCacheDir = nil }

    // MARK: - Read current glyphs

    /// Returns the current glyph image for a digit, or nil if the cache file is absent.
    func currentImage(for key: PasscodeKey) -> UIImage? {
        guard let dir = cacheDir else { return nil }
        let path = dir + "/" + key.filename
        guard let data = (try? Hotd0g.readOptional(path)) ?? nil else { return nil }
        return UIImage(data: data)
    }

    /// Returns all current glyph images keyed by digit.
    func currentImages() -> [Int: UIImage] {
        var result: [Int: UIImage] = [:]
        for key in PasscodeKeypad.keys {
            if let img = currentImage(for: key) {
                result[key.digit] = img
            }
        }
        return result
    }

    // MARK: - Backup / Restore

    private var backupURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Facet/PasscodeThemeBackup")
    }

    var hasBackup: Bool {
        FileManager.default.fileExists(atPath: backupURL.path)
    }

    /// Backs up the current set of keypad images before we overwrite them.
    func backupCurrentImages(log: (String) -> Void) throws {
        guard let dir = cacheDir else {
            throw PasscodeThemeError.noCache("cannot backup")
        }
        let url = backupURL
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var count = 0
        for key in PasscodeKeypad.keys {
            let src = dir + "/" + key.filename
            if let data = try Hotd0g.readOptional(src) {
                try data.write(to: url.appendingPathComponent(key.filename), options: .atomic)
                count += 1
            }
        }
        log("backed up \(count) glyph images")
        FacetLog.shared.append("[passcode] backed up \(count) glyph images")
    }

    /// Restores the original keypad images from backup.
    func restoreBackup(log: (String) -> Void) throws {
        guard let dir = cacheDir else {
            throw PasscodeThemeError.noCache("cannot restore")
        }
        let url = backupURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw PasscodeThemeError.io("no backup found")
        }
        try Hotd0g.grant(dir)
        var count = 0
        for key in PasscodeKeypad.keys {
            let backupFile = url.appendingPathComponent(key.filename)
            if FileManager.default.fileExists(atPath: backupFile.path) {
                let data = try Data(contentsOf: backupFile)
                let dest = dir + "/" + key.filename
                try Hotd0g.writeCreating(dest, data)
                count += 1
            }
        }
        log("restored \(count) glyph images from backup")
        FacetLog.shared.append("[passcode] restored \(count) glyph images")
    }

    // MARK: - Apply single image

    /// Renders a UIImage to the correct glyph PNG size and writes it to the cache.
    @discardableResult
    func applyImage(_ image: UIImage, for key: PasscodeKey, log: (String) -> Void) throws -> Data {
        guard let dir = cacheDir else {
            throw PasscodeThemeError.noCache("cannot write")
        }
        try Hotd0g.grant(dir)

        let size = glyphSize
        let rendered = renderGlyph(image, size: size)
        guard let png = rendered.pngData() else {
            throw PasscodeThemeError.io("PNG encoding failed for digit \(key.digit)")
        }

        let dest = dir + "/" + key.filename
        try Hotd0g.writeCreating(dest, png)
        log("wrote digit \(key.digit) (\(png.count) bytes)")
        FacetLog.shared.append("[passcode] wrote \(key.filename) (\(png.count)B)")
        return png
    }

    /// Apply a full set of images (keyed by digit 0–9).
    func applyImages(_ images: [Int: UIImage], log: (String) -> Void) throws {
        for key in PasscodeKeypad.keys {
            if let img = images[key.digit] {
                try applyImage(img, for: key, log: log)
            }
        }
    }

    // MARK: - .passthm import

    /// Imports a `.passthm` or `.zip` theme archive. These are ZIPs of PNGs that
    /// follow the TelephonyUI naming convention, often inside a subdirectory.
    func importPassthm(at url: URL, log: (String) -> Void) throws -> [Int: UIImage] {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: url)
        let entries = try MiniZip.entries(in: data)
        log("archive has \(entries.count) entries")

        var result: [Int: UIImage] = [:]
        for entry in entries {
            let name = (entry.name as NSString).lastPathComponent
            guard name.lowercased().hasSuffix(".png"), !entry.name.contains("__MACOSX"),
                  let digit = matchDigitFromFilename(name),
                  let png = try? MiniZip.extract(entry, from: data),
                  let image = UIImage(data: png) else { continue }
            result[digit] = image
        }
        guard !result.isEmpty else {
            throw PasscodeThemeError.invalidTheme("no valid keypad images found in archive")
        }
        log("found \(result.count) keypad images in theme")
        return result
    }

    /// Scans a directory (recursively) for keypad glyph PNGs.
    func scanForGlyphs(in directory: URL) -> [Int: UIImage] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return [:]
        }
        var result: [Int: UIImage] = [:]
        while let fileURL = enumerator.nextObject() as? URL {
            guard fileURL.pathExtension.lowercased() == "png" else { continue }
            let name = fileURL.lastPathComponent
            if let digit = matchDigitFromFilename(name),
               let data = try? Data(contentsOf: fileURL),
               let image = UIImage(data: data) {
                result[digit] = image
            }
        }
        return result
    }

    /// Matches a filename to a digit. Supports:
    ///  - "en-3-D E F–white.png" (TelephonyUI standard)
    ///  - "3.png", "key_3.png", "digit_3.png" (common theme formats)
    ///  - "keypad-mask-3@2x.png" / "keypad-mask-3-bold@2x.png"
    private func matchDigitFromFilename(_ name: String) -> Int? {
        // TelephonyUI standard: "en-{digit}..."
        if name.hasPrefix("en-") {
            let afterPrefix = name.dropFirst(3)
            if let first = afterPrefix.first, first.isNumber {
                return Int(String(first))
            }
        }
        // "keypad-mask-{digit}..."
        if name.hasPrefix("keypad-mask-") {
            let afterPrefix = name.dropFirst(12)
            if let first = afterPrefix.first, first.isNumber {
                return Int(String(first))
            }
        }
        // Plain "{digit}.png" or prefixed like "key_{digit}.png"
        let stem = (name as NSString).deletingPathExtension
        if stem.count == 1, let d = Int(stem), (0...9).contains(d) {
            return d
        }
        // "key_3", "digit_3" etc.
        if let last = stem.split(separator: "_").last, last.count == 1,
           let d = Int(last), (0...9).contains(d) {
            return d
        }
        return nil
    }

    // MARK: - Image rendering

    /// Target glyph size. 225×225 for 3× devices, 150×150 for 2×.
    var glyphSize: CGSize {
        let scale = UIScreen.main.scale
        return scale >= 3 ? CGSize(width: 225, height: 225) : CGSize(width: 150, height: 150)
    }

    /// Renders an image into a circle-clipped, correctly sized glyph PNG.
    func renderGlyph(_ source: UIImage, size: CGSize) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let rect = CGRect(origin: .zero, size: size)
            // Fill transparent
            ctx.cgContext.clear(rect)
            // Draw scaled to fill within the square
            let aspect = source.size.width / source.size.height
            var drawRect = rect
            if aspect > 1 {
                // Wider: crop sides
                let newW = size.height * aspect
                drawRect = CGRect(x: -(newW - size.width) / 2, y: 0, width: newW, height: size.height)
            } else {
                // Taller: crop top/bottom
                let newH = size.width / aspect
                drawRect = CGRect(x: 0, y: -(newH - size.height) / 2, width: size.width, height: newH)
            }
            source.draw(in: drawRect)
        }
    }

    /// Renders a text glyph (emoji or short text) as a white-on-clear image.
    func renderTextGlyph(_ text: String, size: CGSize) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { ctx in
            let rect = CGRect(origin: .zero, size: size)
            ctx.cgContext.clear(rect)
            let fontSize = min(size.width, size.height) * 0.65
            let font = UIFont.systemFont(ofSize: fontSize, weight: .medium)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor.white,
            ]
            let textSize = (text as NSString).size(withAttributes: attributes)
            let origin = CGPoint(
                x: (rect.width - textSize.width) / 2,
                y: (rect.height - textSize.height) / 2
            )
            (text as NSString).draw(at: origin, withAttributes: attributes)
        }
    }

    // MARK: - Remove theme (delete cache so system regenerates defaults)

    /// Removes all custom keypad images so the system regenerates its defaults.
    func removeTheme(log: (String) -> Void) throws {
        guard let dir = cacheDir else {
            throw PasscodeThemeError.noCache("cannot remove")
        }
        try Hotd0g.grant(dir)
        var count = 0
        for key in PasscodeKeypad.keys {
            let path = dir + "/" + key.filename
            if ((try? Hotd0g.readOptional(path)) ?? nil) != nil {
                try Hotd0g.remove(path)
                count += 1
            }
        }
        log("removed \(count) glyph images (system will regenerate defaults)")
        FacetLog.shared.append("[passcode] removed \(count) cached glyphs")
    }

    // MARK: - Diagnostics

    func diagnostics() -> String {
        var lines: [String] = []
        lines.append("cache: \(cacheDir ?? "not found")")
        if let dir = cacheDir {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: dir))?.sorted() ?? []
            let pngs = files.filter { $0.hasSuffix(".png") }
            lines.append("files: \(files.count) total, \(pngs.count) PNGs")
            for key in PasscodeKeypad.keys {
                let path = dir + "/" + key.filename
                if let data = (try? Hotd0g.readOptional(path)) ?? nil {
                    lines.append("  \(key.filename): \(data.count)B")
                } else {
                    lines.append("  \(key.filename): absent")
                }
            }
        }
        lines.append("backup: \(hasBackup ? "yes" : "no")")
        lines.append("glyph size: \(Int(glyphSize.width))×\(Int(glyphSize.height))")
        return lines.joined(separator: "\n")
    }
}

// MARK: - Minimal ZIP reader (stored + deflate) for .passthm archives

enum MiniZip {
    struct Entry {
        let name: String
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private static func u16(_ d: Data, _ o: Int) -> UInt16 {
        UInt16(d[d.startIndex + o]) | UInt16(d[d.startIndex + o + 1]) << 8
    }
    private static func u32(_ d: Data, _ o: Int) -> UInt32 {
        UInt32(u16(d, o)) | UInt32(u16(d, o + 2)) << 16
    }

    static func entries(in d: Data) throws -> [Entry] {
        // Find End Of Central Directory record (scan backwards).
        guard d.count >= 22 else { throw PasscodeThemeError.invalidTheme("not a ZIP archive") }
        var eocd = -1
        var i = d.count - 22
        let floor = max(0, d.count - 22 - 65_535)
        while i >= floor {
            if u32(d, i) == 0x06054b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw PasscodeThemeError.invalidTheme("not a ZIP archive") }
        let count = Int(u16(d, eocd + 10))
        var p = Int(u32(d, eocd + 16))
        var out: [Entry] = []
        for _ in 0..<count {
            guard p + 46 <= d.count, u32(d, p) == 0x02014b50 else { break }
            let method = u16(d, p + 10)
            let csize = Int(u32(d, p + 20))
            let usize = Int(u32(d, p + 24))
            let nlen = Int(u16(d, p + 28))
            let xlen = Int(u16(d, p + 30))
            let clen = Int(u16(d, p + 32))
            let off = Int(u32(d, p + 42))
            guard p + 46 + nlen <= d.count else { break }
            let nameData = d.subdata(in: (d.startIndex + p + 46)..<(d.startIndex + p + 46 + nlen))
            let name = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1) ?? ""
            out.append(Entry(name: name, method: method, compressedSize: csize,
                             uncompressedSize: usize, localHeaderOffset: off))
            p += 46 + nlen + xlen + clen
        }
        return out
    }

    static func extract(_ e: Entry, from d: Data) throws -> Data {
        let h = e.localHeaderOffset
        guard h + 30 <= d.count, u32(d, h) == 0x04034b50 else {
            throw PasscodeThemeError.invalidTheme("bad local header")
        }
        let start = h + 30 + Int(u16(d, h + 26)) + Int(u16(d, h + 28))
        guard start + e.compressedSize <= d.count else {
            throw PasscodeThemeError.invalidTheme("truncated entry")
        }
        let raw = d.subdata(in: (d.startIndex + start)..<(d.startIndex + start + e.compressedSize))
        switch e.method {
        case 0: return raw
        case 8: return try inflate(raw, expected: e.uncompressedSize)
        default: throw PasscodeThemeError.invalidTheme("unsupported compression \(e.method)")
        }
    }

    /// Raw DEFLATE decode via Apple's Compression framework (COMPRESSION_ZLIB is raw deflate).
    private static func inflate(_ src: Data, expected: Int) throws -> Data {
        let capacity = max(expected, 1)
        var dst = Data(count: capacity)
        let n = dst.withUnsafeMutableBytes { dp -> Int in
            src.withUnsafeBytes { sp -> Int in
                compression_decode_buffer(
                    dp.bindMemory(to: UInt8.self).baseAddress!, capacity,
                    sp.bindMemory(to: UInt8.self).baseAddress!, src.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard n > 0 else { throw PasscodeThemeError.invalidTheme("inflate failed") }
        dst.count = n
        return dst
    }
}
