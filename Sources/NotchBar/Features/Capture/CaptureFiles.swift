import CoreGraphics
import Foundation

/// Where captures go and what they're called. Plain functions with no app state, so they can
/// be checked on their own.
enum CaptureFiles {
    /// "Screenshot 2026-12-14 at 16.41.07.png", the way macOS names its own.
    static func fileName(prefix: String, ext: String, date: Date) -> String {
        "\(baseName(prefix: prefix, date: date)).\(ext)"
    }

    private static func baseName(prefix: String, date: Date, calendar: Calendar = Calendar(identifier: .gregorian),
                                 timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "\(prefix) \(formatter.string(from: date))"
    }

    /// The first name in `folder` that isn't taken, adding " 2", " 3" and so on.
    static func uniqueURL(in folder: URL, prefix: String, ext: String, date: Date,
                          exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> URL {
        let first = folder.appendingPathComponent(fileName(prefix: prefix, ext: ext, date: date))
        guard exists(first) else { return first }
        var n = 2
        while true {
            let url = folder.appendingPathComponent("\(baseName(prefix: prefix, date: date)) \(n).\(ext)")
            if !exists(url) { return url }
            n += 1
        }
    }

    /// The folder macOS saves screenshots to (`defaults read com.apple.screencapture location`),
    /// or the Desktop when none is set or it's gone.
    static func saveFolder(preference: String? = CFPreferencesCopyAppValue("location" as CFString,
                                                                          "com.apple.screencapture" as CFString) as? String,
                           fileManager: FileManager = .default) -> URL {
        if let preference, !preference.isEmpty {
            let path = (preference as NSString).expandingTildeInPath
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        return fileManager.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Desktop", isDirectory: true)
    }

    /// The size, in pixels, to capture a display at: its current mode's real pixel size when
    /// known, otherwise its size in points times the backing scale. `evenOnly` rounds down to
    /// even numbers, which video encoders need.
    static func pixelSize(modePixels: (width: Int, height: Int)?, points: CGSize, scale: CGFloat,
                          evenOnly: Bool) -> (width: Int, height: Int) {
        var width = modePixels?.width ?? Int((points.width * scale).rounded())
        var height = modePixels?.height ?? Int((points.height * scale).rounded())
        if evenOnly {
            width -= width % 2
            height -= height % 2
        }
        return (max(2, width), max(2, height))
    }

    /// "0:42", "12:05" or "1:02:03".
    static func durationLabel(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600, m = total % 3600 / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
