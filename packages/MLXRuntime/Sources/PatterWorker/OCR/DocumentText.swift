import Foundation

/// Turns the OCR model's output into plain text for reading and translation.
enum DocumentText {
    private static let inlineMath = try! NSRegularExpression(pattern: #"\\\((.+?)\\\)|\\\[(.+?)\\\]"#, options: [.dotMatchesLineSeparators])
    private static let wrapper = try! NSRegularExpression(pattern: #"\\(?:text|mathrm|mathbf|mathit|textbf|textit|operatorname)\s*\{([^{}]*)\}"#)
    private static let raised = try! NSRegularExpression(pattern: #"([\^_])\s*(?:\{([^{}]*)\}|(\S))"#)
    private static let symbols: [(String, String)] = [
        ("\\rightarrow", "→"), ("\\leftarrow", "←"), ("\\leftrightarrow", "↔"), ("\\Rightarrow", "⇒"), ("\\uparrow", "↑"),
        ("\\downarrow", "↓"), ("\\to", "→"), ("\\times", "×"), ("\\div", "÷"), ("\\pm", "±"), ("\\cdot", "·"), ("\\bullet", "•"),
        ("\\leq", "≤"), ("\\geq", "≥"), ("\\le", "≤"), ("\\ge", "≥"), ("\\neq", "≠"), ("\\approx", "≈"), ("\\sim", "~"),
        ("\\circ", "°"), ("\\degree", "°"), ("\\infty", "∞"), ("\\ldots", "…"), ("\\dots", "…"), ("\\checkmark", "✓"),
        ("\\square", "□"), ("\\star", "★"), ("\\alpha", "α"), ("\\beta", "β"), ("\\gamma", "γ"), ("\\delta", "δ"), ("\\Delta", "Δ"),
        ("\\mu", "μ"), ("\\pi", "π"), ("\\sigma", "σ"), ("\\Omega", "Ω"), ("\\%", "%"), ("\\$", "$"), ("\\&", "&"), ("\\#", "#"),
        ("\\,", " "), ("\\;", " "), ("\\quad", " "), ("~", " "),
    ].sorted { $0.0.count > $1.0.count }
    private static let superscripts: [Character: Character] = ["0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵", "6": "⁶", "7": "⁷",
                                                              "8": "⁸", "9": "⁹", "+": "⁺", "-": "⁻", "n": "ⁿ", "°": "°"]
    private static let subscripts: [Character: Character] = ["0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄", "5": "₅", "6": "₆", "7": "₇",
                                                            "8": "₈", "9": "₉", "+": "₊", "-": "₋"]

    /// The model writes arrows, units and footnote marks as LaTeX. Simple ones become characters; real formulas stay as written.
    static func clean(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.contains("\\(") || result.contains("\\[") else { return result }
        for match in inlineMath.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed() {
            let group = match.range(at: 1).location == NSNotFound ? 2 : 1
            guard let whole = Range(match.range, in: result), let inner = Range(match.range(at: group), in: result) else { continue }
            result.replaceSubrange(whole, with: plain(String(result[inner])))
        }
        return result
    }

    private static func plain(_ math: String) -> String {
        var result = math
        result = wrapper.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "$1")
        for (command, symbol) in symbols { result = result.replacingOccurrences(of: command, with: symbol) }
        for match in raised.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed() {
            let group = match.range(at: 2).location == NSNotFound ? 3 : 2
            guard let whole = Range(match.range, in: result), let inner = Range(match.range(at: group), in: result) else { continue }
            let table = result[whole].first == "^" ? superscripts : subscripts
            let mapped = result[inner].filter { $0 != " " }.map { table[$0] }
            if !mapped.contains(nil) { result.replaceSubrange(whole, with: String(mapped.compactMap { $0 })) }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// How many tokens to drop when the output has started to repeat itself, keeping one copy. Nil while it reads normally.
    static func repeatedTail(_ tokens: [Int]) -> Int? {
        // Dotted lines and rows of dashes repeat too, so only a long run counts.
        let minimum = 64, copies = 4
        guard tokens.count >= minimum, tokens.count.isMultiple(of: 16) else { return nil }
        for period in 1...(min(128, tokens.count / copies)) {
            let run = max(minimum, period * copies)
            guard run <= tokens.count else { break }
            let start = tokens.count - run
            if (start + period..<tokens.count).allSatisfy({ tokens[$0] == tokens[$0 - period] }) { return run - period }
        }
        return nil
    }
}
