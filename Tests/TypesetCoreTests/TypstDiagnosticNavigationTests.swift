// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Testing
@testable import TypesetCore

private func diagnostic(
    _ file: String,
    at location: Int,
    _ message: String = "unknown variable: x",
    severity: TypstDiagnosticSeverity = .error
) -> TypstSourceDiagnostic {
    TypstSourceDiagnostic(file: file, range: NSRange(location: location, length: 1), severity: severity, message: message)
}

@Test func dismissedDiagnosticStaysDismissedWhereverItsMessageRecursInTheFile() {
    var dismissals = TypstDiagnosticDismissals()
    dismissals.dismiss(diagnostic("main.typ", at: 10))

    // The same error, moved by an edit above it, or repeated further down.
    #expect(dismissals.contains(diagnostic("main.typ", at: 42)))
    // A different message, a different severity, or another file is news.
    #expect(!dismissals.contains(diagnostic("main.typ", at: 10, "unknown variable: y")))
    #expect(!dismissals.contains(diagnostic("main.typ", at: 10, severity: .warning)))
    #expect(!dismissals.contains(diagnostic("chapter.typ", at: 10)))
}

@Test func restoringADiagnosticShowsItsPopupAgain() {
    var dismissals = TypstDiagnosticDismissals()
    dismissals.dismiss(diagnostic("main.typ", at: 10))
    dismissals.restore(diagnostic("main.typ", at: 99))

    #expect(!dismissals.contains(diagnostic("main.typ", at: 10)))
    #expect(dismissals.isEmpty)
}

@Test func successfulCompileForgetsOnlyTheDismissalsOfFixedDiagnostics() {
    var dismissals = TypstDiagnosticDismissals()
    let fixed = diagnostic("main.typ", at: 10, "unknown variable: x")
    let remaining = diagnostic("main.typ", at: 20, "unused import", severity: .warning)
    dismissals.dismiss(fixed)
    dismissals.dismiss(remaining)

    dismissals.forgetFixed(afterSuccessfulCompileReporting: [diagnostic("main.typ", at: 25, "unused import", severity: .warning)])

    #expect(!dismissals.contains(fixed))
    #expect(dismissals.contains(remaining))
}

@Test func nextIssueStepsLineByLineAndWrapsAround() {
    let text = "one\ntwo\nthree\nfour\n"
    let ns = text as NSString
    let two = ns.range(of: "two").location
    let three = ns.range(of: "three").location
    let four = ns.range(of: "four").location
    let diagnostics = [
        diagnostic("main.typ", at: four, "d"),
        diagnostic("main.typ", at: two, "a"),
        // A second diagnostic on line two is not a stop of its own.
        diagnostic("main.typ", at: two + 2, "b"),
    ]
    func target(_ direction: TypstDiagnosticNavigator.Direction, from caret: Int) -> String? {
        TypstDiagnosticNavigator.target(
            direction,
            from: caret,
            in: "main.typ",
            diagnostics: diagnostics,
            fileOrder: ["main.typ"],
            text: { _ in text }
        )?.message
    }

    #expect(target(.next, from: 0) == "a")
    #expect(target(.next, from: two + 1) == "d")
    #expect(target(.next, from: three) == "d")
    #expect(target(.next, from: four) == "a")
    #expect(target(.previous, from: four + 2) == "a")
    #expect(target(.previous, from: three) == "a")
    #expect(target(.previous, from: two) == "d")
}

@Test func nextIssueCrossesFilesInOrder() {
    let texts = ["main.typ": "a\nb\n", "b.typ": "x\n", "a.typ": "y\n"]
    let diagnostics = [
        diagnostic("b.typ", at: 0, "in b"),
        diagnostic("main.typ", at: 0, "in main"),
        diagnostic("a.typ", at: 0, "in a"),
    ]
    func target(_ direction: TypstDiagnosticNavigator.Direction, from caret: Int, in file: String) -> String? {
        TypstDiagnosticNavigator.target(
            direction,
            from: caret,
            in: file,
            diagnostics: diagnostics,
            fileOrder: ["main.typ"],
            text: { texts[$0] ?? "" }
        )?.message
    }

    // The compile target first, then the rest alphabetically.
    #expect(target(.next, from: 0, in: "main.typ") == "in a")
    #expect(target(.next, from: 0, in: "a.typ") == "in b")
    #expect(target(.next, from: 0, in: "b.typ") == "in main")
    #expect(target(.previous, from: 0, in: "main.typ") == "in b")
    // From a file with no issues of its own, by where that file falls.
    #expect(target(.next, from: 0, in: "aa.typ") == "in b")
    // From before the compile target's first line, its first issue is next.
    #expect(target(.next, from: -1, in: "main.typ") == "in main")
    #expect(target(.previous, from: -1, in: "main.typ") == "in b")
}

@Test func nextIssueIsNilWithoutDiagnostics() {
    #expect(TypstDiagnosticNavigator.target(
        .next,
        from: 0,
        in: "main.typ",
        diagnostics: [],
        fileOrder: ["main.typ"],
        text: { _ in "" }
    ) == nil)
}
