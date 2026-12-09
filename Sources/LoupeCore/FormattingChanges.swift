import Foundation
import SwiftTreeSitter

/// Change blocks that only reformat code, as gofmt, prettier and rubocop do, found by comparing
/// tree-sitter readings of the new file with and without each block undone.
///
/// A reading is the file's syntax tree in order: each named node opening and closing, and its
/// tokens. Whitespace is left out, and so is what a formatter adds or drops without changing the
/// program: a trailing comma before a closing bracket, a script's or Go's `;`, the quotes around
/// a simple string, and a script's parentheses that group nothing. The tree's shape is still
/// compared, so a line break or `;` that changes the statements, or indentation that changes
/// Python's blocks, changes the reading. Strings are compared as written, quotes aside, and
/// comments as written, each line trimmed, so changing a comment's words isn't formatting but
/// reindenting it is. Imports are compared as written too, their order included. A file whose
/// new side, or a block whose undoing, doesn't parse cleanly has nothing hidden.
public extension FileDiff {
    /// The largest file, in bytes, whose formatting is compared, as each block parses it again.
    static let formattingLimit = 400_000

    /// Whether any change block could be formatting alone, judged from its lines with
    /// whitespace and the characters formatters add or drop left out, so only such files are
    /// read and parsed.
    var mayHaveFormattingChanges: Bool {
        guard !isBinary, change != .added, change != .deleted, FormattingRules(path: path) != nil else { return false }
        return hunks.indices.contains { changeBlocks(in: $0).contains(where: \.mayBeFormatting) }
    }

    /// This diff with each change block that only reformats code shown as unchanged lines, as
    /// `newText`, the file at the head, has them. A hunk left with no changes goes, and one
    /// left with long runs of unchanged lines is cut down to the changes, as git cuts hunks.
    func hidingFormatting(newText: String) -> FileDiff {
        guard newText.utf16.count <= Self.formattingLimit, let rules = FormattingRules(path: path) else { return self }
        let blocks = hunks.indices.flatMap { changeBlocks(in: $0) }.filter(\.mayBeFormatting)
        let newFile = Self.lines(of: newText)
        guard !blocks.isEmpty, blocks.count <= maximumBlocks, shows(newFile), let parser = rules.parser() else { return self }
        let ending = newText.hasSuffix("\n") ? "\n" : ""
        guard let reading = rules.read(newFile.joined(separator: "\n") + ending, parsedBy: parser) else { return self }
        let quiet = blocks.filter { block in
            var undone = newFile
            undone.replaceSubrange(block.newLines, with: block.old.map(\.text))
            return rules.read(undone.joined(separator: "\n") + ending, parsedBy: parser) == reading
        }
        guard !quiet.isEmpty else { return self }
        var file = self
        file.hidesFormatting = true
        file.hunks = hunks.enumerated().flatMap { index, hunk in
            let own = quiet.filter { $0.hunk == index }
            return own.isEmpty ? [hunk] : hunk.quieting(own).trimmed()
        }
        return file
    }
}

/// Whether putting `old` in place of the lines at `range` in `code`, in the file at `path`, leaves
/// it reading the same once formatting is left out. Code that doesn't parse cleanly on its own
/// reads differently.
func reformats(_ range: Range<Int>, of code: [String], as old: [String], path: String) -> Bool {
    guard !range.isEmpty, !old.isEmpty, squashed(old) == squashed(Array(code[range])) else { return false }
    guard let rules = FormattingRules(path: path), let parser = rules.parser(), let reading = rules.read(code.joined(separator: "\n"), parsedBy: parser) else { return false }
    var undone = code
    undone.replaceSubrange(range, with: old)
    return rules.read(undone.joined(separator: "\n"), parsedBy: parser) == reading
}

// Files with more candidate blocks than this aren't compared, as each parses the file again.
private let maximumBlocks = 200
// Unchanged lines kept around changes, as git keeps them.
private let contextLines = 3

/// A run of deleted and added lines with no unchanged line between them.
private struct ChangeBlock {
    let hunk: Int
    /// Its lines' indices in the hunk.
    let lines: Range<Int>
    let old: [DiffLine]
    let new: [DiffLine]

    /// The new file's lines it adds, as indices into them.
    var newLines: Range<Int> {
        let numbers = new.compactMap(\.newLine)
        return (numbers.first ?? 1) - 1..<(numbers.last ?? 0)
    }

    /// Whether it changes lines on both sides, the same once whitespace and what formatters add
    /// or drop are left out. A block adding or removing lines alone, blank ones included, stays,
    /// as it does when whitespace is hidden.
    var mayBeFormatting: Bool {
        guard !old.isEmpty, !new.isEmpty, !(old + new).contains(where: \.missingNewline) else { return false }
        return squashed(old.map(\.text)) == squashed(new.map(\.text))
    }
}

private extension FileDiff {
    func changeBlocks(in index: Int) -> [ChangeBlock] {
        let lines = hunks[index].lines
        var blocks: [ChangeBlock] = []
        var start: Int?
        for position in lines.indices + [lines.count] {
            let changed = position < lines.count && !lines[position].isContext
            if changed, start == nil { start = position }
            guard !changed, let first = start else { continue }
            let run = lines[first..<position]
            blocks.append(ChangeBlock(hunk: index, lines: first..<position, old: run.filter(\.isDeletion), new: run.filter(\.isAddition)))
            start = nil
        }
        return blocks
    }

    /// Whether every line the diff shows on the new side is the new file's line.
    func shows(_ newFile: [String]) -> Bool {
        hunks.allSatisfy { hunk in
            hunk.lines.allSatisfy { line in
                line.newLine.map { newFile.indices.contains($0 - 1) && newFile[$0 - 1] == line.text } ?? true
            }
        }
    }
}

private extension Hunk {
    /// The hunk with `blocks` as unchanged lines, as the new file has them. Where a block
    /// rewraps lines, each old line is numbered on the row it ends up in, the last on the last.
    func quieting(_ blocks: [ChangeBlock]) -> Hunk {
        var hunk = self
        for block in blocks.reversed() {
            let olds = block.old.compactMap(\.oldLine)
            let rows = block.new.enumerated().compactMap { index, line -> DiffLine? in
                guard let new = line.newLine else { return nil }
                let old = index == block.new.count - 1 ? olds[olds.count - 1] : olds[min(index, olds.count - 1)]
                return DiffLine(kind: .context(old: old, new: new), text: line.text)
            }
            hunk.lines.replaceSubrange(block.lines, with: rows)
        }
        return hunk
    }

    /// The hunk cut to its changes with a few unchanged lines around them, split where they're
    /// far apart, or nothing when it has none. The rows one old line was rewrapped into stay
    /// together.
    func trimmed() -> [Hunk] {
        var groups: [ClosedRange<Int>] = []
        for index in lines.indices where !lines[index].isContext {
            if let last = groups.last, index - last.upperBound - 1 <= 2 * contextLines {
                groups[groups.count - 1] = last.lowerBound...index
            } else {
                groups.append(index...index)
            }
        }
        func sharesOld(_ index: Int, _ other: Int) -> Bool {
            lines[index].oldLine != nil && lines[index].oldLine == lines[other].oldLine
        }
        return groups.map { group in
            var first = max(0, group.lowerBound - contextLines)
            var last = min(lines.count - 1, group.upperBound + contextLines)
            while first > 0, sharesOld(first, first - 1) { first -= 1 }
            while last < lines.count - 1, sharesOld(last, last + 1) { last += 1 }
            var hunk = self
            hunk.lines = Array(lines[first...last])
            hunk.reheader()
            return hunk
        }
    }
}

private extension DiffLine {
    var isContext: Bool { if case .context = kind { true } else { false } }
}

/// How one language's code is read, and what in it is formatting.
private struct FormattingRules {
    private let language: SyntaxLanguage
    private let family: Family

    enum Family {
        case script, go, python, ruby, rust, other
    }

    init?(path: String) {
        guard let language = SyntaxLanguage(path: path), let family = supported[language.rawValue] else { return nil }
        self.language = language
        self.family = family
    }

    func parser() -> Parser? {
        guard let grammar = Grammar.load(language) else { return nil }
        let parser = Parser()
        return (try? parser.setLanguage(grammar.language)) == nil ? nil : parser
    }

    /// The file's reading, or nil when it doesn't parse cleanly.
    func read(_ text: String, parsedBy parser: Parser) -> [String]? {
        guard let tree = parser.parse(text), let root = tree.rootNode, !root.hasError else { return nil }
        var reading = Reading(source: text as NSString)
        let cursor = root.treeCursor
        walk: while let node = cursor.currentNode {
            if reading.visit(node, rules: self), cursor.goToFirstChild() { continue }
            while !cursor.gotoNextSibling() {
                guard cursor.gotoParent() else { break walk }
                reading.close()
            }
        }
        while !reading.frames.isEmpty { reading.close() }
        return reading.tokens
    }

    func isImport(_ type: String) -> Bool {
        type.contains("import") || type == "use_declaration" || type == "using_directive"
    }

    /// Lists in which a comma before the closing bracket means nothing.
    func allowsTrailingComma(_ type: String) -> Bool {
        trailingCommaLists[family]?.contains(type) ?? false
    }

    /// A `;` the tree's statements already say, which scripts and Go may leave out.
    func dropsSemicolon(_ type: String) -> Bool {
        type == ";" && (family == .script || family == .go)
    }

    /// Whether a script's `(expr)` is `expr`: around a name or literal anywhere, or around a
    /// whole value where one goes, but never around a sequence or in an operator, where it can
    /// change what's grouped.
    func dropsParentheses(_ node: Node, parentType: String?) -> Bool {
        guard family == .script, node.nodeType == "parenthesized_expression", node.namedChildCount == 1,
              let inner = node.namedChild(at: 0)?.nodeType, let parentType
        else { return false }
        if primaryExpressions.contains(inner) { return true }
        return wholeValueParents.contains(parentType) && !["sequence", "comment", "yield", "generator"].contains { inner.contains($0) }
    }

    /// A string as compared: a simple one in a language where quote style means nothing loses
    /// its quotes' style.
    func atom(_ type: String, _ text: String) -> String {
        guard type == "string", [.script, .python, .ruby].contains(family), let quote = text.first, quote == "'" || quote == "\"",
              text.count >= 2, text.last == quote
        else { return text }
        let content = text.dropFirst().dropLast()
        let special: Set<Character> = family == .ruby ? ["'", "\"", "\\", "\n", "#"] : ["'", "\"", "\\", "\n"]
        return content.contains(where: special.contains) ? text : "\"\(content)\""
    }
}

/// A file's reading as it's walked.
private struct Reading {
    struct Frame {
        let type: String
        let isNamed: Bool
        let end: Int
        var covered: Int
        /// Inside an import, where everything counts as written.
        let isStrict: Bool
        /// A script's parentheses that group nothing, left out with the node.
        let dropsParentheses: Bool
        let allowsTrailingComma: Bool
        /// A comma held back until what follows shows whether it's trailing.
        var heldComma = false
    }

    let source: NSString
    var tokens: [String] = []
    var frames: [Frame] = []

    /// Reads a node, and whether to go into its children.
    mutating func visit(_ node: Node, rules: FormattingRules) -> Bool {
        let type = node.nodeType ?? ""
        let range = node.range
        if !frames.isEmpty {
            gap(from: frames[frames.count - 1].covered, to: range.location)
            frames[frames.count - 1].covered = max(frames[frames.count - 1].covered, NSMaxRange(range))
        }
        let parent = frames.last
        let strict = parent?.isStrict ?? false
        // Only what's read as written is copied out, as a node's text can be the whole file.
        var text: String { source.substring(with: range) }
        if type.contains("comment") {
            append("#" + text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n"))
            return false
        }
        if isAtom(type) {
            append("$" + (strict ? text : rules.atom(type, text)))
            return false
        }
        if node.childCount == 0 {
            if text.allSatisfy(\.isWhitespace) { return false }
            if !strict, !node.isNamed {
                if parent?.dropsParentheses == true, type == "(" || type == ")" { return false }
                if rules.dropsSemicolon(type) { return false }
                if type == ",", parent?.allowsTrailingComma == true {
                    append(nil)
                    frames[frames.count - 1].heldComma = true
                    return false
                }
            }
            append(node.isNamed ? "\(type)\u{0}\(text)" : text, closing: !node.isNamed && [")", "]", "}"].contains(type))
            return false
        }
        let isStrict = strict || rules.isImport(type)
        let drops = !isStrict && rules.dropsParentheses(node, parentType: parent?.type)
        append(node.isNamed && !drops ? ">" + type : nil)
        frames.append(Frame(
            type: type, isNamed: node.isNamed && !drops, end: NSMaxRange(range), covered: range.location, isStrict: isStrict,
            dropsParentheses: drops, allowsTrailingComma: !isStrict && rules.allowsTrailingComma(type)
        ))
        return true
    }

    /// Ends the innermost node.
    mutating func close() {
        guard let open = frames.last else { return }
        gap(from: open.covered, to: open.end)
        let frame = frames.removeLast()
        if frame.heldComma { tokens.append(",") }
        if frame.isNamed { tokens.append("<") }
    }

    /// Adds a token, first settling a held comma: dropped before a closing bracket, as it's
    /// trailing, and kept before anything else.
    private mutating func append(_ token: String?, closing: Bool = false) {
        if let last = frames.indices.last, frames[last].heldComma {
            frames[last].heldComma = false
            if !closing { tokens.append(",") }
        }
        if let token { tokens.append(token) }
    }

    /// Text in a node that none of its children covers, which some grammars leave out of the
    /// tree.
    private mutating func gap(from start: Int, to end: Int) {
        guard end > start else { return }
        let text = source.substring(with: NSRange(location: start, length: end - start))
        let words = text.split(whereSeparator: \.isWhitespace)
        if !words.isEmpty { append("~" + words.joined(separator: " ")) }
    }

    private func isAtom(_ type: String) -> Bool {
        type.contains("string") || atomTypes.contains(type)
    }
}

/// Languages whose readings are trusted, by the highlighter's name for them.
private let supported: [String: FormattingRules.Family] = [
    "javascript": .script, "jsx": .script, "typescript": .script, "tsx": .script,
    "go": .go, "python": .python, "ruby": .ruby, "rust": .rust,
    "java": .other, "cSharp": .other, "json": .other, "yaml": .other, "hcl": .other, "css": .other, "scss": .other,
]

/// Nodes compared whole, as written, besides those named for strings.
private let atomTypes: Set<String> = [
    "regex", "jsx_text", "heredoc_body", "heredoc_template", "quoted_template", "template_literal",
    "char_literal", "rune_literal", "character_literal",
]

private let trailingCommaLists: [FormattingRules.Family: Set<String>] = [
    .script: [
        "arguments", "formal_parameters", "array", "object", "object_pattern", "array_pattern", "named_imports",
        "export_clause", "enum_body", "type_arguments", "type_parameters", "object_type", "tuple_type",
    ],
    .go: ["argument_list", "parameter_list", "literal_value", "type_arguments", "type_parameter_list"],
    // A tuple of one is a parenthesised value without its comma, so a different tree.
    .python: ["argument_list", "parameters", "list", "dictionary", "set", "tuple"],
    .ruby: ["argument_list", "array", "hash"],
    .rust: [
        "arguments", "parameters", "array_expression", "field_initializer_list", "field_declaration_list",
        "enum_variant_list", "type_arguments", "type_parameters", "struct_pattern", "tuple_struct_pattern", "slice_pattern",
        "ordered_field_declaration_list",
    ],
]

/// Script expressions with no operator inside for parentheses to group.
private let primaryExpressions: Set<String> = [
    "jsx_element", "jsx_self_closing_element", "jsx_fragment", "identifier", "number", "string", "template_string",
    "true", "false", "null", "undefined", "this",
]

/// Script nodes that take an expression whole, so parentheses around it group nothing.
private let wholeValueParents: Set<String> = [
    "return_statement", "variable_declarator", "assignment_expression", "augmented_assignment_expression",
    "arrow_function", "jsx_expression", "arguments", "array", "pair", "template_substitution", "await_expression",
    "spread_element", "yield_expression", "throw_statement", "expression_statement", "export_statement",
]

/// Lines' text without whitespace or the characters formatters add or drop, to rule out
/// changes that can't be formatting alone without parsing.
private func squashed(_ lines: [String]) -> String {
    String(lines.lazy.flatMap(\.self).filter { !$0.isWhitespace && !",;()'\"".contains($0) })
}
