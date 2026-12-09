// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The error and warning popups the user has sent away. A dismissal sticks to
/// what a diagnostic says rather than where it is: compiler ranges shift with
/// every edit above them, and a message the user has read once need not pop
/// up again wherever it recurs in the same file. The diagnostic itself stays
/// marked in the text; only its popup is held back.
public struct TypstDiagnosticDismissals: Equatable, Sendable {
    private struct Subject: Hashable, Sendable {
        var file: String
        var severity: TypstDiagnosticSeverity
        var message: String

        init(_ diagnostic: TypstSourceDiagnostic) {
            file = diagnostic.file
            severity = diagnostic.severity
            message = diagnostic.message
        }
    }

    private var subjects: Set<Subject> = []

    public init() {}

    public var isEmpty: Bool {
        subjects.isEmpty
    }

    public func contains(_ diagnostic: TypstSourceDiagnostic) -> Bool {
        subjects.contains(Subject(diagnostic))
    }

    public mutating func dismiss(_ diagnostic: TypstSourceDiagnostic) {
        subjects.insert(Subject(diagnostic))
    }

    /// Lets the diagnostic's popup show again: going to an issue on purpose
    /// asks to see it.
    public mutating func restore(_ diagnostic: TypstSourceDiagnostic) {
        subjects.remove(Subject(diagnostic))
    }

    /// Forgets the dismissals of diagnostics that a successful compile no
    /// longer reports. They were fixed, so if they come back they are news.
    /// Only a successful compile can say so: a failed one stops at the stage
    /// that failed (a syntax error, mid-edit, keeps every later error from
    /// being reported), so what it leaves out has not necessarily been fixed.
    public mutating func forgetFixed(afterSuccessfulCompileReporting diagnostics: [TypstSourceDiagnostic]) {
        guard !subjects.isEmpty else { return }
        subjects.formIntersection(diagnostics.map(Subject.init))
    }
}

/// Steps through a document's issues for Next Issue and Previous Issue. The
/// editor shows one popup for the caret's line, so issues are visited a line
/// at a time: a second diagnostic on the same line is not a stop of its own.
public enum TypstDiagnosticNavigator {
    public enum Direction: Sendable {
        case next
        case previous
    }

    /// The diagnostic to go to from `caret` in `file`, or `nil` when there are
    /// none. Files are visited in `fileOrder`, then any others alphabetically,
    /// and the search wraps around, so with a single issue it lands back on it.
    /// `text` gives each file's contents, to find the line a diagnostic is on.
    /// A negative `caret` stands before the file's first line.
    public static func target(
        _ direction: Direction,
        from caret: Int,
        in file: String,
        diagnostics: [TypstSourceDiagnostic],
        fileOrder: [String],
        text: (String) -> String
    ) -> TypstSourceDiagnostic? {
        guard !diagnostics.isEmpty else { return nil }

        var files = fileOrder
        let others = Set(diagnostics.map(\.file)).union([file]).subtracting(fileOrder)
        files.append(contentsOf: others.sorted())
        let rank = Dictionary(files.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })

        var texts: [String: NSString] = [:]
        func lineStart(of location: Int, in path: String) -> Int {
            let contents: NSString
            if let cached = texts[path] {
                contents = cached
            } else {
                contents = text(path) as NSString
                texts[path] = contents
            }
            let clamped = min(max(0, location), contents.length)
            return contents.lineRange(for: NSRange(location: clamped, length: 0)).location
        }

        struct Stop {
            var file: Int
            var line: Int
            var diagnostic: TypstSourceDiagnostic

            func precedes(_ other: (file: Int, line: Int)) -> Bool {
                file != other.file ? file < other.file : line < other.line
            }

            func follows(_ other: (file: Int, line: Int)) -> Bool {
                file != other.file ? file > other.file : line > other.line
            }
        }

        var stops: [Stop] = []
        var seenLines: Set<String> = []
        let ordered = diagnostics.enumerated().sorted { lhs, rhs in
            let left = (rank[lhs.element.file] ?? 0, lhs.element.range.location, lhs.offset)
            let right = (rank[rhs.element.file] ?? 0, rhs.element.range.location, rhs.offset)
            return left < right
        }
        for (_, diagnostic) in ordered {
            let line = lineStart(of: diagnostic.range.location, in: diagnostic.file)
            guard seenLines.insert("\(diagnostic.file)\u{0}\(line)").inserted else { continue }
            stops.append(Stop(file: rank[diagnostic.file] ?? 0, line: line, diagnostic: diagnostic))
        }

        let here = (file: rank[file] ?? 0, line: caret < 0 ? -1 : lineStart(of: caret, in: file))
        switch direction {
        case .next:
            return (stops.first { $0.follows(here) } ?? stops.first)?.diagnostic
        case .previous:
            return (stops.last { $0.precedes(here) } ?? stops.last)?.diagnostic
        }
    }
}
