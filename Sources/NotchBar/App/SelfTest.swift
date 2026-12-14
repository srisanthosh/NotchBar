import AppKit
import ImageIO
import UniformTypeIdentifiers

/// `NotchBar --selftest`: checks the clipboard history without touching the real clipboard or the
/// real history folder. Every case uses its own private pasteboard and a temporary folder.
@MainActor
enum SelfTest {
    @MainActor private struct Env {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.local.notchbar.selftest.\(UUID())"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("notchbar-selftest-\(UUID())", isDirectory: true)
        let suite = "com.local.notchbar.selftest.\(UUID())"
        var defaults: UserDefaults { UserDefaults(suiteName: suite)! }

        func store() -> ClipboardStore {
            ClipboardStore(persist: true, pasteboard: pasteboard, folder: folder, defaults: defaults)
        }
        func teardown() {
            pasteboard.releaseGlobally()
            try? FileManager.default.removeItem(at: folder)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
    }

    private struct Failure: Error { let message: String }

    static func run() -> Int32 {
        var failures: Int32 = 0
        func test(_ name: String, _ body: (Env) throws -> Void) {
            let env = Env()
            defer { env.teardown() }
            do {
                try body(env)
                print("PASS  \(name)")
            } catch let failure as Failure {
                print("FAIL  \(name): \(failure.message)")
                failures += 1
            } catch {
                print("FAIL  \(name): \(error)")
                failures += 1
            }
        }

        test("50,000-character text round trip") { env in
            let store = env.store()
            let text = String(String((0..<4000).map { "Line \($0) \u{FC}n\u{EF}code \u{2713}\n" }.joined()).prefix(50_000))
            try expect(text.count == 50_000, "test text has \(text.count) characters")
            copyText(text, to: env.pasteboard)
            try capture(store)
            try expect(store.items.count == 1, "expected 1 item, got \(store.items.count)")
            let item = store.items[0]
            try expect(item.kind == .text, "kind is \(item.kind)")
            try expect((item.text?.count ?? 0) <= 2_000, "preview kept \(item.text?.count ?? 0) characters in memory")
            try expect(item.dataFile != nil && item.digest != nil, "no archive or digest")
            env.pasteboard.clearContents()
            store.copy(item)
            try expect(env.pasteboard.string(forType: .string) == text, "text came back different")
            try capture(store)
            try expect(store.items.count == 1, "copying back made a new item")
        }

        test("link") { env in
            let store = env.store()
            copyText("https://example.com/path?q=1", to: env.pasteboard)
            try capture(store)
            try expect(store.items.first?.kind == .link, "kind is \(String(describing: store.items.first?.kind))")
            try expect(store.items.first?.text == "https://example.com/path?q=1", "text changed")
            env.pasteboard.clearContents()
            store.copy(store.items[0])
            try expect(env.pasteboard.string(forType: .string) == "https://example.com/path?q=1", "link came back different")
        }

        test("RTF with plain text keeps the RTF") { env in
            let store = env.store()
            let attributed = NSAttributedString(string: "Bold words", attributes: [.font: NSFont.boldSystemFont(ofSize: 18)])
            let rtf = try attributed.data(from: NSRange(location: 0, length: attributed.length),
                                          documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
            put(env.pasteboard, [(.string, Data("Bold words".utf8)), (.rtf, rtf)])
            try capture(store)
            try expect(store.items.count == 1 && store.items[0].kind == .text, "expected one text item")
            env.pasteboard.clearContents()
            store.copy(store.items[0])
            try expect(env.pasteboard.data(forType: .rtf) == rtf, "RTF lost or changed")
            try expect(env.pasteboard.string(forType: .string) == "Bold words", "plain text lost")
        }

        test("3000x2000 PNG round trips at full size with identical bytes") { env in
            let store = env.store()
            let png = try makeImage(width: 3000, height: 2000, seed: 1, type: .png)
            put(env.pasteboard, [(.png, png)])
            try capture(store)
            try expect(store.items.count == 1 && store.items[0].kind == .image, "expected one image item")
            let item = store.items[0]
            try expect(item.imageType == "public.png", "imageType is \(item.imageType ?? "nil")")
            let stored = try Data(contentsOf: env.folder.appendingPathComponent(item.imageFile ?? "missing"))
            try expect(stored == png, "stored file differs from the copied PNG")
            let size = pixelSize(stored)
            try expect(size == CGSize(width: 3000, height: 2000), "stored size is \(size)")
            env.pasteboard.clearContents()
            store.copy(item)
            try expect(env.pasteboard.data(forType: .png) == png, "PNG came back different")
            if let thumb = store.image(for: item), let cg = thumb.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                try expect(max(cg.width, cg.height) <= 320, "thumbnail is \(cg.width)x\(cg.height)")
            } else {
                throw Failure(message: "no thumbnail")
            }
            store.releaseThumbnails()
            try expect(store.image(for: item) != nil, "thumbnail not rebuilt after release")
        }

        test("image plus a URL string is saved as an image") { env in
            let store = env.store()
            let png = try makeImage(width: 400, height: 300, seed: 2, type: .png)
            put(env.pasteboard, [(.string, Data("https://example.com/cat.png".utf8)), (.png, png)])
            try capture(store)
            try expect(store.items.count == 1 && store.items[0].kind == .image, "kind is \(String(describing: store.items.first?.kind))")
            env.pasteboard.clearContents()
            store.copy(store.items[0])
            try expect(env.pasteboard.data(forType: .png) == png, "image lost")
            try expect(env.pasteboard.string(forType: .string) == "https://example.com/cat.png", "URL string lost")
        }

        test("TIFF-only becomes a full-size PNG") { env in
            let store = env.store()
            let tiff = try makeImage(width: 3000, height: 2000, seed: 3, type: .tiff)
            put(env.pasteboard, [(.tiff, tiff)])
            try capture(store)
            try expect(store.items.count == 1 && store.items[0].kind == .image, "expected one image item")
            let item = store.items[0]
            try expect(item.imageType == "public.png", "imageType is \(item.imageType ?? "nil")")
            let stored = try Data(contentsOf: env.folder.appendingPathComponent(item.imageFile ?? "missing"))
            try expect(stored.starts(with: [0x89, 0x50, 0x4E, 0x47]), "stored file is not a PNG")
            try expect(pixelSize(stored) == CGSize(width: 3000, height: 2000), "stored size is \(pixelSize(stored))")
            env.pasteboard.clearContents()
            store.copy(item)
            try expect(env.pasteboard.data(forType: .png) == stored, "PNG came back different")
        }

        test("file URLs") { env in
            let store = env.store()
            try FileManager.default.createDirectory(at: env.folder, withIntermediateDirectories: true)
            let a = env.folder.appendingPathComponent("a.txt"), b = env.folder.appendingPathComponent("b.txt")
            try Data("a".utf8).write(to: a)
            try Data("b".utf8).write(to: b)
            env.pasteboard.clearContents()
            env.pasteboard.writeObjects([a as NSURL, b as NSURL])
            try capture(store)
            try expect(store.items.count == 1 && store.items[0].kind == .file, "expected one file item")
            let expected = [a, b].map { $0.resolvingSymlinksInPath().path }
            try expect(store.items[0].files?.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == expected, "files differ")
            env.pasteboard.clearContents()
            store.copy(store.items[0])
            let back = (env.pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] ?? []).map { $0.resolvingSymlinksInPath().path }
            try expect(back == expected, "files came back as \(back)")
        }

        test("concealed copies are skipped") { env in
            let store = env.store()
            put(env.pasteboard, [(.string, Data("secret".utf8)), (NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"), Data())])
            try capture(store)
            try expect(store.items.isEmpty, "saved \(store.items.count) item(s)")
        }

        test("the same PNG twice gives one item") { env in
            let store = env.store()
            let png = try makeImage(width: 600, height: 400, seed: 4, type: .png)
            let other = try makeImage(width: 600, height: 400, seed: 5, type: .png)
            put(env.pasteboard, [(.png, png)])
            try capture(store)
            put(env.pasteboard, [(.png, other)])
            try capture(store)
            put(env.pasteboard, [(.png, png)])
            try capture(store)
            try expect(store.items.count == 2, "expected 2 items, got \(store.items.count)")
            try expect(store.items[0].imageFile != store.items[1].imageFile, "same file twice")
            store.flush()
            let files = try FileManager.default.contentsOfDirectory(atPath: env.folder.path).filter { $0 != "history.json" }
            try expect(files.count == 2, "left \(files.count) files on disk: \(files)")
            // Same image copied in a row.
            put(env.pasteboard, [(.png, png)])
            try capture(store)
            try expect(store.items.count == 2, "a repeat made \(store.items.count) items")
        }

        test("a second store on the same folder loads the same history") { env in
            let first = env.store()
            copyText("hello", to: env.pasteboard)
            try capture(first)
            copyText("https://example.com", to: env.pasteboard)
            try capture(first)
            put(env.pasteboard, [(.png, try makeImage(width: 300, height: 200, seed: 6, type: .png))])
            try capture(first)
            first.flush()
            let stray = env.folder.appendingPathComponent("stray.bin")
            try Data("x".utf8).write(to: stray)
            let second = env.store()
            second.flush()
            try expect(second.items == first.items, "items differ")
            try expect(second.items.map(\.kind) == [.image, .link, .text], "kinds are \(second.items.map(\.kind))")
            try expect(!FileManager.default.fileExists(atPath: stray.path), "unreferenced file was not removed")
            for item in second.items {
                for name in [item.imageFile, item.dataFile].compactMap({ $0 }) {
                    try expect(FileManager.default.fileExists(atPath: env.folder.appendingPathComponent(name).path), "\(name) was removed")
                }
            }
        }

        test("a corrupt history.json is moved aside") { env in
            try FileManager.default.createDirectory(at: env.folder, withIntermediateDirectories: true)
            let garbage = Data("{ this is not json".utf8)
            try garbage.write(to: env.folder.appendingPathComponent("history.json"))
            let store = env.store()
            try expect(store.items.isEmpty, "loaded items from garbage")
            func asideFiles() throws -> [String] {
                try FileManager.default.contentsOfDirectory(atPath: env.folder.path).filter { $0.hasPrefix("history.corrupt-") }
            }
            try expect(try asideFiles().count == 1, "no corrupt copy was kept")
            copyText("fresh", to: env.pasteboard)
            try capture(store)
            store.flush()
            let aside = try asideFiles()
            try expect(aside.count == 1 && (try Data(contentsOf: env.folder.appendingPathComponent(aside[0]))) == garbage, "the corrupt copy changed")
            let fresh = try JSONDecoder().decode([ClipItem].self, from: Data(contentsOf: env.folder.appendingPathComponent("history.json")))
            try expect(fresh.count == 1, "new history.json has \(fresh.count) items")
        }

        test("an old-format history still loads and copies back") { env in
            try FileManager.default.createDirectory(at: env.folder, withIntermediateDirectories: true)
            let png = try makeImage(width: 200, height: 100, seed: 7, type: .png)
            try png.write(to: env.folder.appendingPathComponent("old.png"))
            let textID = UUID().uuidString, imageID = UUID().uuidString
            let json = """
            [{"id":"\(textID)","kind":"text","text":"legacy text","date":700000000,"pinned":true},
             {"id":"\(imageID)","kind":"image","imageFile":"old.png","date":700000100,"pinned":false}]
            """
            try Data(json.utf8).write(to: env.folder.appendingPathComponent("history.json"))
            let store = env.store()
            try expect(store.items.count == 2, "loaded \(store.items.count) items")
            try expect(store.items[0].dataFile == nil && store.items[0].digest == nil, "old item has new fields")
            let text = store.items[0], image = store.items[1]
            env.pasteboard.clearContents()
            store.copy(text)
            try expect(env.pasteboard.string(forType: .string) == "legacy text", "old text came back different")
            env.pasteboard.clearContents()
            store.copy(image)
            try expect(NSImage(pasteboard: env.pasteboard) != nil, "old image was not copied")
            try expect(store.image(for: image) != nil, "old image has no thumbnail")
            store.flush()
            try expect(FileManager.default.fileExists(atPath: env.folder.appendingPathComponent("old.png").path), "old image file removed")
        }

        // Screen capture file helpers: pure functions, no permission needed.
        test("capture file names, numbering, save folder and pixel sizes") { _ in
            var parts = DateComponents()
            (parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second) = (2026, 12, 14, 16, 41, 7)
            let date = Calendar(identifier: .gregorian).date(from: parts)!
            let name = CaptureFiles.fileName(prefix: "Screenshot", ext: "png", date: date)
            try expect(name == "Screenshot 2026-12-14 at 16.41.07.png", "name was \(name)")
            let folder = URL(fileURLWithPath: "/tmp/x", isDirectory: true)
            let taken: Set<String> = ["Screenshot 2026-12-14 at 16.41.07.png", "Screenshot 2026-12-14 at 16.41.07 2.png"]
            let next = CaptureFiles.uniqueURL(in: folder, prefix: "Screenshot", ext: "png", date: date) { taken.contains($0.lastPathComponent) }
            try expect(next.lastPathComponent == "Screenshot 2026-12-14 at 16.41.07 3.png", "numbered name was \(next.lastPathComponent)")
            let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
            try expect(CaptureFiles.saveFolder(preference: "/no/such/folder").standardizedFileURL == desktop.standardizedFileURL,
                       "a missing save folder didn't fall back to the Desktop")
            try expect(CaptureFiles.saveFolder(preference: "~").path == NSHomeDirectory(), "~ wasn't expanded")
            let odd = CaptureFiles.pixelSize(modePixels: (3457, 2235), points: .zero, scale: 2, evenOnly: true)
            try expect(odd == (3456, 2234), "video size wasn't rounded to even numbers: \(odd)")
            let fromPoints = CaptureFiles.pixelSize(modePixels: nil, points: CGSize(width: 1728, height: 1117), scale: 2, evenOnly: false)
            try expect(fromPoints == (3456, 2234), "points times scale gave \(fromPoints)")
            try expect(CaptureFiles.durationLabel(83) == "1:23" && CaptureFiles.durationLabel(3723) == "1:02:03", "duration labels are wrong")
        }

        print(failures == 0 ? "All cases passed." : "\(failures) case(s) failed.")
        print("Memory: \(footprintMegabytes()) MB physical footprint")
        return failures
    }

    // MARK: Helpers

    private static func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        if !condition { throw Failure(message: message()) }
    }

    /// Polls the store the way the timer does, then waits for the background writes.
    private static func capture(_ store: ClipboardStore) throws {
        store.pollNow()
        store.flush()
    }

    private static func copyText(_ text: String, to pasteboard: NSPasteboard) {
        put(pasteboard, [(.string, Data(text.utf8))])
    }

    /// Writes one pasteboard item with the given types.
    private static func put(_ pasteboard: NSPasteboard, _ entries: [(NSPasteboard.PasteboardType, Data)]) {
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        for (type, data) in entries { item.setData(data, forType: type) }
        pasteboard.writeObjects([item])
    }

    private static func makeImage(width: Int, height: Int, seed: UInt8, type: UTType) throws -> Data {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { throw Failure(message: "no bitmap context") }
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                pixels[i] = UInt8(truncatingIfNeeded: x &* Int(seed) &+ y / 7)
                pixels[i + 1] = UInt8(truncatingIfNeeded: y &+ x / 5 &* Int(seed))
                pixels[i + 2] = UInt8(truncatingIfNeeded: (x ^ y) &+ Int(seed))
                pixels[i + 3] = 255
            }
        }
        guard let image = context.makeImage() else { throw Failure(message: "no image") }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { throw Failure(message: "no encoder") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure(message: "encoding failed") }
        return out as Data
    }

    private static func pixelSize(_ data: Data) -> CGSize {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return .zero }
        return CGSize(width: width, height: height)
    }

    private static func footprintMegabytes() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? String(format: "%.1f", Double(info.phys_footprint) / 1_048_576) : "unknown"
    }
}
