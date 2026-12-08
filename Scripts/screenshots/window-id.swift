// Prints the window number of a process's main window, for `screencapture -l`.
//
//   swift window-id.swift <pid> [title]
//
// The largest normal (layer 0) window the process has on screen wins; with a
// title, only windows whose title contains it count. Exits 1 when none is
// found, so a script can wait for the window by trying again.
import CoreGraphics
import Foundation

let arguments = CommandLine.arguments.dropFirst()
guard let pid = arguments.first.flatMap(Int32.init) else {
    FileHandle.standardError.write(Data("usage: window-id <pid> [title]\n".utf8))
    exit(2)
}
let title = arguments.dropFirst().first

let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
    as? [[String: Any]] ?? []

let candidates = windows.filter { window in
    (window[kCGWindowOwnerPID as String] as? Int32) == pid
        && (window[kCGWindowLayer as String] as? Int) == 0
        && (title.map { (window[kCGWindowName as String] as? String)?.contains($0) == true } ?? true)
}

func area(_ window: [String: Any]) -> Double {
    let bounds = window[kCGWindowBounds as String] as? [String: Double] ?? [:]
    return (bounds["Width"] ?? 0) * (bounds["Height"] ?? 0)
}

guard let best = candidates.max(by: { area($0) < area($1) }),
      let number = best[kCGWindowNumber as String] as? Int else { exit(1) }
let bounds = best[kCGWindowBounds as String] as? [String: Double] ?? [:]
print(number, Int(bounds["Width"] ?? 0), Int(bounds["Height"] ?? 0))
