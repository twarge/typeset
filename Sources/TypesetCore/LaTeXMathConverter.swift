// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Turns an equation in LaTeX into Typst's math markup.
///
/// The on-device model that reads handwriting knows LaTeX far better than it
/// knows Typst, so it is asked for LaTeX and this translates. It covers what
/// people write by hand, not LaTeX at large: a command it doesn't know is an
/// error rather than a guess.
public enum LaTeXMathConverter {
    public enum Failure: Error, Equatable {
        case unknownCommand(String)
        case unbalanced
        case empty
    }

    /// The same for LaTeX read from handwriting, where an x is easily taken
    /// for a multiplication sign. One with nothing on one side to multiply
    /// has to be the letter. Digits read one at a time are one number.
    public static func typst(fromHandwritten latex: String) throws -> String {
        let trimmed = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        return try typst(from: trimmed
            .replacing(/(^|[=(\[{,+\-&])(\s*)\\times(?![A-Za-z])/) { "\($0.output.1)\($0.output.2)x" }
            .replacing(/\\times(?![A-Za-z])(\s*)(?=$|[=)\]},+^_&])/) { "x\($0.output.1)" }
            .replacing(/([0-9]) +(?=[0-9])/) { $0.output.1 })
    }

    public static func typst(from latex: String) throws -> String {
        var parser = Parser(tokens: tokens(in: body(of: latex)))
        let pieces = try parser.sequence(until: { _ in false })
        guard parser.isAtEnd else { throw Failure.unbalanced }
        let result = joined(pieces).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { throw Failure.empty }
        return result
    }

    /// The equation alone, without the delimiters or code fence around it.
    private static func body(of latex: String) -> String {
        var text = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            text = text.split(separator: "\n", omittingEmptySubsequences: false).dropFirst()
                .prefix { !$0.hasPrefix("```") }.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for (open, close) in [("$$", "$$"), ("\\[", "\\]"), ("\\(", "\\)"), ("$", "$")]
        where text.hasPrefix(open) && text.hasSuffix(close) && text.count >= open.count + close.count {
            return String(text.dropFirst(open.count).dropLast(close.count))
        }
        return text
    }

    // MARK: Tokens

    private enum Token: Equatable {
        case command(String)
        case number(String)
        case character(Character)
    }

    private static func tokens(in text: String) -> [Token] {
        var result: [Token] = []
        var rest = Substring(text)
        while let character = rest.first {
            rest = rest.dropFirst()
            if character == "\\" {
                let name = rest.prefix { $0.isASCII && $0.isLetter }
                if name.isEmpty {
                    guard let symbol = rest.first else { break }
                    result.append(.command(String(symbol)))
                    rest = rest.dropFirst()
                } else {
                    result.append(.command(String(name)))
                    rest = rest.dropFirst(name.count)
                }
            } else if character.isASCII, character.isNumber {
                var number = String(character)
                while let next = rest.first {
                    // A point belongs to the number only with a digit after it.
                    let isDigit = next.isASCII && next.isNumber
                    let isPoint = next == "." && !number.contains(".")
                        && rest.dropFirst().first.map { $0.isASCII && $0.isNumber } == true
                    guard isDigit || isPoint else { break }
                    number.append(next)
                    rest = rest.dropFirst()
                }
                result.append(.number(number))
            } else {
                // Spaces are kept for `\text`, and skipped everywhere else.
                result.append(.character(character))
            }
        }
        return result
    }

    // MARK: Pieces

    /// A stretch of Typst, with what matters for what may stand beside it.
    private struct Piece {
        enum Kind {
            /// One thing to Typst: a letter, a number, a name or a call.
            case atom
            /// An operator's name, which may take its argument in parentheses.
            case function
            /// `^…`, `_…` or primes, belonging to the piece before.
            case script
            case fraction
            case open
            case close
            case punctuation
            case lineBreak
        }

        var text: String
        var kind: Kind
        /// A fraction's two parts, for the form a script can be hung on.
        var parts: (String, String)?

        init(_ text: String, _ kind: Kind = .atom) {
            self.text = text
            self.kind = kind
        }
    }

    private static func joined(_ pieces: [Piece]) -> String {
        var result = ""
        var previous: Piece?
        for (index, piece) in pieces.enumerated() {
            var text = piece.text
            // `(a)/(b)^2` would square the b.
            if let parts = piece.parts, pieces.indices.contains(index + 1), pieces[index + 1].kind == .script {
                text = "frac(\(escaped(parts.0)), \(escaped(parts.1)))"
            }
            if let previous {
                let isTight = switch (previous.kind, piece.kind) {
                case (_, .script), (_, .close), (_, .punctuation), (.open, _): true
                // `f(x)` and `sin(x)`, but not `arrow.r(x)`, which is a call.
                case (.function, .open): true
                case (.atom, .open): previous.text.count == 1 && previous.text.first?.isLetter == true
                default: false
                }
                if !isTight, !result.hasSuffix("\n") { result += " " }
            } else if piece.kind == .script {
                result += "\"\""
            }
            result += text
            previous = piece
        }
        return result
    }

    /// `text` as an argument in a call, where these would end the argument or
    /// name it. Those already inside a call or a string are left alone.
    private static func escaped(_ text: String) -> String {
        var result = ""
        var isInString = false
        var isEscaped = false
        // Whether each open parenthesis is a call's, whose commas are its own.
        var calls: [Bool] = []
        for character in text {
            if isEscaped {
                isEscaped = false
            } else if character == "\\" {
                isEscaped = true
            } else if character == "\"" {
                isInString.toggle()
            } else if !isInString {
                switch character {
                case "(":
                    let name = result.reversed().prefix { $0.isLetter || $0 == "." }
                    calls.append(calls.last == true || calledNames.contains(String(name.reversed())))
                case ")": _ = calls.popLast()
                case ",", ";", ":": if calls.last != true { result += "\\" }
                default: break
                }
            }
            result.append(character)
        }
        return result
    }

    /// The Typst functions this writes calls to.
    private static let calledNames: Set<String> = [
        "frac", "sqrt", "root", "binom", "mat", "cases", "op", "bb", "cal", "scr", "bold", "italic", "frak", "sans",
        "mono", "upright", "arrow", "hat", "macron", "tilde", "dot", "dot.double", "overline", "underline", "overbrace",
        "underbrace", "cancel", "acute", "grave", "breve", "caron", "limits",
    ]

    // MARK: Parser

    private struct Parser {
        var tokens: [Token]
        var index = 0
        /// Past an integral sign, `dx` is a differential.
        var hasIntegral = false

        init(tokens: [Token]) { self.tokens = tokens }

        var isAtEnd: Bool { index >= tokens.count }
        var current: Token? { isAtEnd ? nil : tokens[index] }

        mutating func skipSpaces() {
            while case .character(let character)? = current, character.isWhitespace { index += 1 }
        }

        mutating func sequence(until isEnd: (Token) -> Bool) throws -> [Piece] {
            var pieces: [Piece] = []
            while true {
                skipSpaces()
                guard let token = current, !isEnd(token) else { return pieces }
                if token == .character("}") { return pieces }
                pieces += try next()
            }
        }

        /// `{…}`, or the single thing standing in for it.
        mutating func argument() throws -> [Piece] {
            skipSpaces()
            guard let token = current else { throw Failure.unbalanced }
            if token == .character("{") { return try group() }
            // `\frac12` is a half: an argument without braces is one digit.
            if case .number(let digits) = token, digits.count > 1 {
                tokens[index] = .number(String(digits.dropFirst()))
                return [Piece(String(digits.prefix(1)))]
            }
            return try next()
        }

        private mutating func group() throws -> [Piece] {
            index += 1
            let pieces = try sequence(until: { _ in false })
            guard current == .character("}") else { throw Failure.unbalanced }
            index += 1
            return pieces
        }

        /// The text of `{…}` as written, for `\text` and the like.
        private mutating func rawGroup() throws -> String {
            skipSpaces()
            guard current == .character("{") else {
                defer { index += 1 }
                if case .character(let character)? = current { return String(character) }
                throw Failure.unbalanced
            }
            index += 1
            var depth = 1
            var text = ""
            while let token = current {
                index += 1
                switch token {
                case .character("{"): depth += 1
                case .character("}"):
                    depth -= 1
                    if depth == 0 { return text }
                case .character(let character): text.append(character)
                case .number(let number): text += number
                case .command(let name): text += name.count == 1 ? name : ""
                }
            }
            throw Failure.unbalanced
        }

        private mutating func next() throws -> [Piece] {
            guard let token = current else { throw Failure.unbalanced }
            if token == .character("{") { return try group() }
            index += 1
            switch token {
            case .number(let number): return [Piece(number)]
            case .command(let name): return try command(name)
            case .character(let character): return try self.character(character)
            }
        }

        private mutating func character(_ character: Character) throws -> [Piece] {
            switch character {
            case "^", "_":
                let pieces = try argument()
                let primes = pieces.filter { $0.text == "prime" }.count
                if character == "^", primes > 0, primes == pieces.count {
                    return [Piece(String(repeating: "'", count: primes), .script)]
                }
                return [Piece(String(character) + LaTeXMathConverter.operand(pieces), .script)]
            case "'": return [Piece("'", .script)]
            case "(", "[": return [Piece(String(character), .open)]
            case ")", "]": return [Piece(String(character), .close)]
            case ",", ";": return [Piece(String(character), .punctuation)]
            case "&": return [Piece("&")]
            case "~": return []
            case "d" where hasIntegral:
                skipSpaces()
                // `dx`, but not the d of an ordinary product.
                if case .character(let variable)? = current, variable.isLetter { return [Piece("dif")] }
                if case .command(let name)? = current, LaTeXMathConverter.greek.contains(name) { return [Piece("dif")] }
                return [Piece("d")]
            // These mean something in Typst that they don't in LaTeX.
            case "/", "#", "$", "\"", "\\": return [Piece("\\\(character)")]
            case "*": return [Piece("*")]
            default: return [Piece(String(character))]
            }
        }

        private mutating func command(_ name: String) throws -> [Piece] {
            if let symbol = LaTeXMathConverter.symbols[name] {
                if symbol.hasPrefix("integral") { hasIntegral = true }
                return [Piece(symbol)]
            }
            if LaTeXMathConverter.greek.contains(name) { return [Piece(name)] }
            if LaTeXMathConverter.functions.contains(name) { return [Piece(name, .function)] }
            if let function = LaTeXMathConverter.wrappers[name] {
                return [Piece("\(function)(\(LaTeXMathConverter.escaped(LaTeXMathConverter.joined(try argument()))))")]
            }
            switch name {
            case "\\", "newline", "cr":
                return [Piece("\\\n", .lineBreak)]
            case ",", ":", ";", "!", " ", "quad", "qquad", "thinspace", "displaystyle", "textstyle", "limits", "nolimits",
                 "big", "Big", "bigg", "Bigg", "bigl", "bigr", "Bigl", "Bigr", "middle", "mathstrut", "nonumber":
                return []
            case "left", "right":
                skipSpaces()
                // `\left.` is a delimiter that isn't there.
                if current == .character(".") { index += 1; return [] }
                return []
            case "{", "lbrace": return [Piece("{", .open)]
            case "}", "rbrace": return [Piece("}", .close)]
            case "langle": return [Piece("chevron.l")]
            case "rangle": return [Piece("chevron.r")]
            case "%", "&", "_", "#", "$": return [Piece("\\\(name)")]
            case "frac", "dfrac", "tfrac", "cfrac":
                let top = try argument(), bottom = try argument()
                var piece = Piece(
                    "\(LaTeXMathConverter.operand(top))/\(LaTeXMathConverter.operand(bottom))", .fraction
                )
                piece.parts = (LaTeXMathConverter.joined(top), LaTeXMathConverter.joined(bottom))
                return [piece]
            case "binom", "dbinom", "tbinom":
                let top = try argument(), bottom = try argument()
                return [call("binom", [top, bottom])]
            case "sqrt":
                skipSpaces()
                guard current == .character("[") else { return [call("sqrt", [try argument()])] }
                index += 1
                let degree = try sequence(until: { $0 == .character("]") })
                guard current == .character("]") else { throw Failure.unbalanced }
                index += 1
                return [call("root", [degree, try argument()])]
            case "text", "textrm", "textit", "textbf", "mbox", "mathrm", "textnormal":
                let text = try rawGroup()
                if name == "mathrm", text == "d" { return [Piece("dif")] }
                if LaTeXMathConverter.functions.contains(text) { return [Piece(text, .function)] }
                return [Piece("\"\(text.replacing("\"", with: "\\\""))\"")]
            case "operatorname":
                if current == .character("*") { index += 1 }
                let text = try rawGroup()
                if LaTeXMathConverter.functions.contains(text) { return [Piece(text, .function)] }
                return [Piece("op(\"\(text)\")")]
            case "mathbb", "Bbb":
                let text = try rawGroup()
                // Typst names the doubled capitals after themselves, twice.
                if text.count == 1, let letter = text.first, letter.isASCII, letter.isUppercase {
                    return [Piece("\(letter)\(letter)")]
                }
                return [Piece("bb(\(text))")]
            case "not":
                let negated = try next()
                guard let text = negated.first?.text, let symbol = LaTeXMathConverter.negations[text] else {
                    throw Failure.unknownCommand("not")
                }
                return [Piece(symbol)] + negated.dropFirst()
            case "pmod":
                return [Piece("(", .open), Piece("mod", .function)] + (try argument()) + [Piece(")", .close)]
            case "begin":
                return [try environment(try rawGroup())]
            default:
                throw Failure.unknownCommand(name)
            }
        }

        private func call(_ function: String, _ arguments: [[Piece]]) -> Piece {
            let text = arguments.map { LaTeXMathConverter.escaped(LaTeXMathConverter.joined($0)) }
            return Piece("\(function)(\(text.joined(separator: ", ")))")
        }

        private mutating func environment(_ name: String) throws -> Piece {
            // `array` says how its columns line up, which is left to Typst.
            if name.hasPrefix("array") { _ = try rawGroup() }
            var rows: [[[Piece]]] = [[[]]]
            while true {
                skipSpaces()
                guard let token = current else { throw Failure.unbalanced }
                switch token {
                case .command("end"):
                    index += 1
                    guard try rawGroup() == name else { throw Failure.unbalanced }
                    // A `\\` after the last row starts no other.
                    if rows.count > 1, rows[rows.count - 1].allSatisfy(\.isEmpty) { rows.removeLast() }
                    return try typeset(rows, as: name.replacing("*", with: ""))
                case .command("\\"):
                    index += 1
                    rows.append([[]])
                case .character("&"):
                    index += 1
                    rows[rows.count - 1].append([])
                case .command("hline"):
                    index += 1
                default:
                    rows[rows.count - 1][rows[rows.count - 1].count - 1] += try next()
                }
            }
        }

        private func typeset(_ rows: [[[Piece]]], as environment: String) throws -> Piece {
            func cells(separator: String) -> [String] {
                rows.map { row in row.map { LaTeXMathConverter.escaped(LaTeXMathConverter.joined($0)) }.joined(separator: separator) }
            }
            let delimiters = [
                "matrix": "#none", "smallmatrix": "#none", "array": "#none", "pmatrix": "\"(\"", "bmatrix": "\"[\"",
                "Bmatrix": "\"{\"", "vmatrix": "\"|\"", "Vmatrix": "\"||\"",
            ]
            if let delimiter = delimiters[environment] {
                return Piece("mat(delim: \(delimiter), \(cells(separator: ", ").joined(separator: "; ")))")
            }
            switch environment {
            case "cases":
                return Piece("cases(\(cells(separator: " & ").joined(separator: ", ")))")
            case "align", "aligned", "split", "gather", "gathered", "equation", "eqnarray":
                let lines = rows.map { row in row.map { LaTeXMathConverter.joined($0) }.joined(separator: " &") }
                return Piece(lines.joined(separator: " \\\n"))
            default:
                throw Failure.unknownCommand("begin{\(environment)}")
            }
        }
    }

    /// `pieces` as one side of a fraction or a script, in parentheses (which
    /// Typst drops) unless it is one thing already.
    private static func operand(_ pieces: [Piece]) -> String {
        let text = joined(pieces)
        if pieces.count == 1, pieces[0].kind == .atom || pieces[0].kind == .function,
           text.first?.isLetter == true || text.first?.isNumber == true || text.first == "\"" {
            return text
        }
        return "(\(text))"
    }

    // MARK: Names

    private static let greek: Set<String> = [
        "alpha", "beta", "gamma", "delta", "zeta", "eta", "theta", "iota", "kappa", "lambda", "mu", "nu", "xi", "pi",
        "rho", "sigma", "tau", "upsilon", "chi", "psi", "omega", "Gamma", "Delta", "Theta", "Lambda", "Xi", "Pi",
        "Sigma", "Upsilon", "Phi", "Psi", "Omega",
    ]

    private static let functions: Set<String> = [
        "arccos", "arcsin", "arctan", "arg", "cos", "cosh", "cot", "coth", "csc", "deg", "det", "dim", "exp", "gcd",
        "hom", "inf", "ker", "lcm", "lg", "lim", "liminf", "limsup", "ln", "log", "max", "min", "mod", "sec", "sin",
        "sinh", "sup", "tan", "tanh", "tr", "Pr",
    ]

    private static let wrappers = [
        "mathcal": "cal", "mathscr": "scr", "mathbf": "bold", "boldsymbol": "bold", "bm": "bold", "mathit": "italic",
        "mathfrak": "frak", "mathsf": "sans", "mathtt": "mono", "vec": "arrow", "overrightarrow": "arrow", "hat": "hat",
        "widehat": "hat", "bar": "macron", "tilde": "tilde", "widetilde": "tilde", "dot": "dot", "ddot": "dot.double",
        "overline": "overline", "underline": "underline", "overbrace": "overbrace", "underbrace": "underbrace",
        "cancel": "cancel", "acute": "acute", "grave": "grave", "breve": "breve", "check": "caron",
    ]

    private static let negations = [
        "=": "eq.not", "in": "in.not", "equiv": "equiv.not", "exists": "exists.not", "subset": "subset.not",
        "subset.eq": "subset.eq.not", "supset": "supset.not", "<": "lt.not", ">": "gt.not", "lt.eq": "lt.eq.not",
        "gt.eq": "gt.eq.not", "approx": "approx.not", "tilde.op": "tilde.not", "divides": "divides.not",
        "parallel": "parallel.not",
    ]

    /// Every name on the right is checked against the compiler by a test.
    static let symbols = [
        "epsilon": "epsilon.alt", "varepsilon": "epsilon", "phi": "phi.alt", "varphi": "phi", "vartheta": "theta.alt",
        "varrho": "rho.alt", "varpi": "pi.alt", "varsigma": "sigma.alt", "varkappa": "kappa.alt",
        "pm": "plus.minus", "mp": "minus.plus", "times": "times", "div": "div", "cdot": "dot.op", "ast": "ast.op",
        "star": "star.op", "circ": "compose", "bullet": "bullet", "oplus": "plus.o", "ominus": "minus.o",
        "otimes": "times.o", "odot": "dot.o", "dagger": "dagger", "ddagger": "dagger.double", "wedge": "and",
        "land": "and", "vee": "or", "lor": "or", "neg": "not", "lnot": "not", "setminus": "without",
        "backslash": "backslash", "cap": "inter", "cup": "union", "bigcap": "inter.big", "bigcup": "union.big",
        "sqcup": "union.sq", "sqcap": "inter.sq", "bigoplus": "plus.o.big", "bigotimes": "times.o.big",
        "bigwedge": "and.big", "bigvee": "or.big",
        "le": "lt.eq", "leq": "lt.eq", "leqslant": "lt.eq.slant", "ge": "gt.eq", "geq": "gt.eq",
        "geqslant": "gt.eq.slant", "lt": "<", "gt": ">", "ll": "lt.double", "gg": "gt.double", "ne": "eq.not",
        "neq": "eq.not", "equiv": "equiv", "approx": "approx", "sim": "tilde.op", "simeq": "tilde.eq",
        "cong": "tilde.equiv", "propto": "prop", "prec": "prec", "succ": "succ", "preceq": "prec.eq",
        "succeq": "succ.eq", "coloneqq": "colon.eq", "triangleq": "eq.delta", "parallel": "parallel", "perp": "perp",
        "mid": "divides", "nmid": "divides.not", "vdash": "tack.r", "dashv": "tack.l", "models": "models",
        "vDash": "tack.rr", "top": "top", "bot": "bot",
        "in": "in", "notin": "in.not", "ni": "in.rev", "subset": "subset", "supset": "supset",
        "subseteq": "subset.eq", "supseteq": "supset.eq", "subsetneq": "subset.neq", "supsetneq": "supset.neq",
        "emptyset": "emptyset", "varnothing": "emptyset", "forall": "forall", "exists": "exists",
        "nexists": "exists.not", "therefore": "therefore", "because": "because",
        "sum": "sum", "prod": "product", "coprod": "product.co", "int": "integral", "iint": "integral.double",
        "iiint": "integral.triple", "oint": "integral.cont", "partial": "partial", "nabla": "nabla",
        "infty": "infinity", "prime": "prime", "hbar": "planck", "ell": "ell", "Re": "Re", "Im": "Im",
        "aleph": "aleph", "wp": "pee", "imath": "dotless.i", "jmath": "dotless.j", "angle": "angle",
        "triangle": "triangle.stroked.t", "square": "square.stroked", "Box": "square.stroked",
        "diamond": "diamond.stroked.small", "degree": "degree",
        "to": "arrow.r", "rightarrow": "arrow.r", "leftarrow": "arrow.l", "gets": "arrow.l", "uparrow": "arrow.t",
        "downarrow": "arrow.b", "leftrightarrow": "arrow.l.r", "longrightarrow": "arrow.r.long",
        "longleftarrow": "arrow.l.long", "mapsto": "arrow.r.bar", "Rightarrow": "arrow.r.double",
        "implies": "arrow.r.double.long", "Leftarrow": "arrow.l.double", "impliedby": "arrow.l.double.long",
        "Leftrightarrow": "arrow.l.r.double", "iff": "arrow.l.r.double.long", "hookrightarrow": "arrow.r.hook",
        "twoheadrightarrow": "arrow.r.twohead", "rightleftharpoons": "harpoons.rtlb", "nearrow": "arrow.tr",
        "searrow": "arrow.br", "nwarrow": "arrow.tl", "swarrow": "arrow.bl",
        "ldots": "dots.h", "dots": "dots.h", "cdots": "dots.h.c", "vdots": "dots.v", "ddots": "dots.down",
        "vert": "|", "lvert": "|", "rvert": "|", "|": "bar.v.double", "Vert": "bar.v.double",
        "lVert": "bar.v.double", "rVert": "bar.v.double", "lfloor": "floor.l", "rfloor": "floor.r",
        "lceil": "ceil.l", "rceil": "ceil.r", "bmod": "mod", "colon": "colon", "checkmark": "checkmark",
    ]
}
