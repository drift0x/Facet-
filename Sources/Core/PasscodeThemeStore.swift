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

    /// The keypad glyph cache lives in a folder named like `TelephonyUI-<n>` under
    /// Caches. The number changes between iOS releases, and the folder is only
    /// created after the passcode keypad has been shown, so we list Caches and
    /// take whatever TelephonyUI folder is there (same approach as Cowabunga).
    private static let libraryRoot = "/private/var/mobile/Library"
    private static let cacheBases = ["/private/var/mobile/Library/Caches", "/var/mobile/Library/Caches"]

    private var resolvedCacheDir: String?
    private(set) var lastDiscoveryError: String?

    /// Grants the process access to the mobile Library subtree. The per-folder
    /// fid grant can be refused for cache folders, so we grant the Library root
    /// (the route PlistStore/IconTheme use) and let the process-wide sandbox
    /// extension cover everything beneath it. After this, plain Foundation file
    /// calls on the cache work.
    @discardableResult
    func ensureAccess(log: (String) -> Void = { _ in }) -> Bool {
        if Hotd0g.hasTokenCoverage(for: Self.libraryRoot) { return true }
        do {
            try Hotd0g.grant(Self.libraryRoot)
            log("grant ok: \(Self.libraryRoot)")
            return true
        } catch {
            lastDiscoveryError = error.localizedDescription
            FacetLog.shared.append("[passcode] grant Library failed: \(error.localizedDescription)")
            return false
        }
    }

    var cacheDir: String? {
        if let dir = resolvedCacheDir { return dir }
        guard ensureAccess() else { return nil }

        var errors: [String] = []
        for base in Self.cacheBases {
            do {
                let names = try FileManager.default.contentsOfDirectory(atPath: base)
                let matches = names.filter { $0.contains("TelephonyUI") }
                    .sorted { Self.version(of: $0) > Self.version(of: $1) }
                if let best = matches.first {
                    let dir = base + "/" + best
                    resolvedCacheDir = dir
                    lastDiscoveryError = nil
                    FacetLog.shared.append("[passcode] found cache: \(dir) (\(matches.joined(separator: ", ")))")
                    return dir
                }
                errors.append("\(base): no TelephonyUI folder among \(names.count) entries")
            } catch {
                errors.append("\(base): \(error.localizedDescription)")
            }
        }
        lastDiscoveryError = errors.joined(separator: "; ")
        FacetLog.shared.append("[passcode] cache discovery failed: \(lastDiscoveryError ?? "")")
        return nil
    }

    private static func version(of name: String) -> Int {
        Int(name.split(separator: "-").last.map(String.init) ?? "") ?? 0
    }

    func resetCachePath() { resolvedCacheDir = nil }

    private func noCacheError(_ action: String) -> PasscodeThemeError {
        .noCache(L("open the passcode screen on your Lock Screen once, then try again") + " (\(action))"
                 + (lastDiscoveryError.map { " — " + $0 } ?? ""))
    }

    // MARK: - Glyph file mapping

    /// Maps each digit to the glyph files for it in the cache. Files are matched
    /// by "-<digit>-" in their name (e.g. "en-2-A B C--white.png"), so we never
    /// depend on exact dash characters or locale prefixes.
    func glyphFiles() -> [Int: [String]] {
        guard let dir = cacheDir,
              let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [:] }
        var map: [Int: [String]] = [:]
        for name in names where name.lowercased().hasSuffix(".png") {
            for digit in 0...9 where name.contains("-\(digit)-") {
                map[digit, default: []].append(name)
            }
        }
        for k in map.keys { map[k]?.sort { a, b in
            // Prefer non-mask, "white" variants first for previews.
            let sa = (a.contains("mask") ? 1 : 0), sb = (b.contains("mask") ? 1 : 0)
            return sa != sb ? sa < sb : a < b
        } }
        return map
    }

    // MARK: - Read current glyphs

    func currentImage(for key: PasscodeKey) -> UIImage? {
        guard let dir = cacheDir, let name = glyphFiles()[key.digit]?.first else { return nil }
        return UIImage(contentsOfFile: dir + "/" + name)
    }

    func currentImages() -> [Int: UIImage] {
        guard let dir = cacheDir else { return [:] }
        var result: [Int: UIImage] = [:]
        for (digit, names) in glyphFiles() {
            if let name = names.first, let img = UIImage(contentsOfFile: dir + "/" + name) {
                result[digit] = img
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
        let items = (try? FileManager.default.contentsOfDirectory(atPath: backupURL.path)) ?? []
        return !items.isEmpty
    }

    func backupCurrentImages(log: (String) -> Void) throws {
        guard let dir = cacheDir else { throw noCacheError("backup") }
        let url = backupURL
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var count = 0
        for names in glyphFiles().values {
            for name in names {
                if let data = try? Data(contentsOf: URL(fileURLWithPath: dir + "/" + name)) {
                    try data.write(to: url.appendingPathComponent(name), options: .atomic)
                    count += 1
                }
            }
        }
        log("backed up \(count) glyph images")
        FacetLog.shared.append("[passcode] backed up \(count) glyph images")
    }

    func restoreBackup(log: (String) -> Void) throws {
        guard let dir = cacheDir else { throw noCacheError("restore") }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: backupURL.path)) ?? []
        guard !names.isEmpty else { throw PasscodeThemeError.io("no backup found") }
        guard ensureAccess(log: log) else { throw noCacheError("restore") }
        var count = 0
        for name in names where name.lowercased().hasSuffix(".png") {
            let data = try Data(contentsOf: backupURL.appendingPathComponent(name))
            try writeGlyph(data, to: dir + "/" + name)
            count += 1
        }
        log("restored \(count) glyph images from backup")
        FacetLog.shared.append("[passcode] restored \(count) glyph images")
    }

    // MARK: - Apply

    /// Writes the glyph over every cached file for that digit, keeping each
    /// file's original pixel size so the keypad layout doesn't shift.
    func applyImage(_ image: UIImage, for key: PasscodeKey, log: (String) -> Void) throws {
        guard let dir = cacheDir else { throw noCacheError("write") }
        guard let names = glyphFiles()[key.digit], !names.isEmpty else {
            throw PasscodeThemeError.io("no cached glyph for digit \(key.digit)")
        }
        guard ensureAccess(log: log) else { throw noCacheError("write") }
        for name in names {
            let path = dir + "/" + name
            var size = glyphSize
            if let oldImg = UIImage(contentsOfFile: path) {
                size = CGSize(width: oldImg.size.width * oldImg.scale, height: oldImg.size.height * oldImg.scale)
            }
            let rendered = renderGlyph(image, size: size)
            guard let png = rendered.pngData() else {
                throw PasscodeThemeError.io("PNG encoding failed for digit \(key.digit)")
            }
            try writeGlyph(png, to: path)
            log("wrote digit \(key.digit) → \(name)")
            FacetLog.shared.append("[passcode] wrote \(name) (\(png.count)B)")
        }
    }

    func applyImages(_ images: [Int: UIImage], log: (String) -> Void) throws {
        for key in PasscodeKeypad.keys {
            if let img = images[key.digit] {
                try applyImage(img, for: key, log: log)
            }
        }
    }

    /// Writes a glyph file in place. The cache files already exist, so a plain
    /// atomic write under the granted Library subtree is enough; if that is
    /// refused we fall back to the hotd0g create path.
    private func writeGlyph(_ data: Data, to path: String) throws {
        do {
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch {
            try Hotd0g.writeCreating(path, data)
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
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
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
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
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

    func removeTheme(log: (String) -> Void) throws {
        guard let dir = cacheDir else { throw noCacheError("remove") }
        guard ensureAccess(log: log) else { throw noCacheError("remove") }
        var count = 0
        for names in glyphFiles().values {
            for name in names {
                let path = dir + "/" + name
                do { try FileManager.default.removeItem(atPath: path) }
                catch { try Hotd0g.remove(path) }
                count += 1
            }
        }
        resetCachePath()
        log("removed \(count) glyph images (system will regenerate defaults)")
        FacetLog.shared.append("[passcode] removed \(count) cached glyphs")
    }

    // MARK: - Diagnostics

    func diagnostics() -> String {
        var lines: [String] = []
        lines.append("access: \(ensureAccess() ? "granted" : "denied")")
        lines.append("cache: \(cacheDir ?? "not found")")
        if let err = lastDiscoveryError { lines.append("discovery: \(err)") }
        let files = glyphFiles()
        for digit in 0...9 {
            lines.append("  \(digit): \(files[digit]?.joined(separator: ", ") ?? "none")")
        }
        lines.append("backup: \(hasBackup ? "yes" : "no")")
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
