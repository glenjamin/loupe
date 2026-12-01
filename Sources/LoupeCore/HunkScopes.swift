import Foundation
import SwiftTreeSitter

/// A function, method, type or block in one version of a file, as tree-sitter parses the whole
/// file.
public struct CodeDefinition: Sendable, Equatable {
    /// Its kind and name as the language writes them, such as `func (s *Server) Handle`.
    public let crumb: String
    /// What it is in words, such as "function", for "Show whole function".
    public let noun: String
    /// Its first and last lines, from 1; an `export` or decorator before it counts as its own.
    public let lines: ClosedRange<Int>
}

/// The definitions in one version of a file, outer ones before those inside them.
public struct FileDefinitions: Sendable, Equatable {
    public let definitions: [CodeDefinition]

    /// Nil when the file's language has no grammar, or the file is too large to be worth parsing.
    public init?(path: String, text: String) {
        guard text.utf16.count <= maximumCharacters, let language = SyntaxLanguage(path: path), let grammar = Grammar.load(language) else { return nil }
        let parser = Parser()
        guard (try? parser.setLanguage(grammar.language)) != nil, let tree = parser.parse(text), let root = tree.rootNode else { return nil }
        let source = text as NSString
        var found: [CodeDefinition] = []
        let cursor = root.treeCursor
        walk: while let node = cursor.currentNode {
            if let definition = Self.definition(node, language: language.rawValue, source: source) { found.append(definition) }
            if cursor.goToFirstChild() { continue }
            while !cursor.gotoNextSibling() {
                guard cursor.gotoParent() else { break walk }
            }
        }
        definitions = found.sorted { $0.lines.lowerBound != $1.lines.lowerBound ? $0.lines.lowerBound < $1.lines.lowerBound : $0.lines.upperBound > $1.lines.upperBound }
    }

    private static func definition(_ node: Node, language: String, source: NSString) -> CodeDefinition? {
        // The whole file isn't a scope, though some grammars call it a module.
        guard node.parent != nil, node.isNamed, let group = scopeGroup(node, language: language) else { return nil }
        // An export, decorator or lone declaration around it is part of it.
        var outer = node
        if let parent = node.parent, let type = parent.nodeType,
           ["export_statement", "decorated_definition"].contains(type) || soleDeclarationTypes.contains(type) && parent.namedChildCount == 1 {
            outer = parent
        }
        let first = Int(outer.pointRange.lowerBound.row) + 1
        let end = outer.pointRange.upperBound
        let last = Int(end.row) + 1 - (end.column == 0 && end.row > outer.pointRange.lowerBound.row ? 1 : 0)
        guard last >= first else { return nil }
        let crumb = crumb(of: node, source: source, callable: group == .callable)
        guard !crumb.isEmpty else { return nil }
        return CodeDefinition(crumb: crumb, noun: noun(of: crumb, group: group), lines: first...last)
    }
}

/// Where a hunk's changes are, by the definitions around them.
public struct HunkScope: Sendable, Equatable {
    /// The definitions around the changes, outermost first.
    public let crumbs: [String]
    /// What the innermost is in words, such as "function".
    public let noun: String
    /// The new file's lines of the innermost definition, while the diff still hides some of them.
    public let reveal: ClosedRange<Int>?
    /// Between the crumbs in a hunk header.
    public static let separator = " › "
}

/// What a hunk header's "Show whole function" asks for: the new file's lines to reveal.
public struct ScopeReveal: Sendable, Hashable {
    public let hunk: Int
    public let lines: ClosedRange<Int>
    /// Whether any of the lines are above the hunk, so the definition's first line comes into view.
    public let revealsAbove: Bool
}

public extension FileDiff {
    /// Where each hunk's changes are: by the new file's definitions around the lines it adds, or
    /// for a hunk that only removes lines, the old file's around them, in new line numbers, or
    /// the new file's around where they were when the old isn't parsed. Nil for a hunk outside
    /// every definition.
    func scopes(new: FileDefinitions, old: FileDefinitions?, newLineCount: Int) -> [HunkScope?] {
        hunks.map { hunk in
            let changes = ChangedLines(hunk)
            var chain: [CodeDefinition] = []
            if let added = changes.added {
                chain = new.chain(around: added)
            } else if let deleted = changes.deleted, let old {
                chain = old.chain(around: deleted).map { definition in
                    let first = newLine(forOld: definition.lines.lowerBound)
                    let last = newLine(forOld: definition.lines.upperBound, endingAt: true)
                    return CodeDefinition(crumb: definition.crumb, noun: definition.noun, lines: first...max(first, last))
                }
            } else if let point = changes.point {
                chain = new.chain(around: max(1, point - 1)...point)
            }
            guard let inner = chain.last else { return nil }
            let lines = max(1, inner.lines.lowerBound)...max(1, min(newLineCount, inner.lines.upperBound))
            return HunkScope(crumbs: chain.map(\.crumb), noun: inner.noun, reveal: hidesAny(of: lines, newLineCount: newLineCount) ? lines : nil)
        }
    }

    /// This diff with every hidden line of the new file in `lines` revealed, as the expand
    /// arrows reveal them, given the new file's lines.
    func revealing(_ lines: ClosedRange<Int>, newFile: [String]) -> FileDiff {
        guard let last = hunks.indices.last else { return self }
        var file = self
        let end = hunks[last].newLines.upperBound
        if lines.lowerBound <= end, min(lines.upperBound, newFile.count) >= end {
            file = file.expanding(ContextExpansion(hunk: last, direction: .below, lines: min(lines.upperBound, newFile.count) - end + 1), newFile: newFile)
        }
        // From the last hunk up, so hunks that merge don't move those still to come.
        for index in stride(from: last, through: 0, by: -1) {
            let top = file.hunks[index].newLines.lowerBound
            let floor = index > 0 ? file.hunks[index - 1].newLines.upperBound : 1
            let from = max(floor, lines.lowerBound)
            let to = min(top - 1, lines.upperBound)
            guard from <= to else { continue }
            if to == top - 1 {
                file = file.expanding(ContextExpansion(hunk: index, direction: .above, lines: top - from), newFile: newFile)
            } else if from == floor, index > 0 {
                file = file.expanding(ContextExpansion(hunk: index - 1, direction: .below, lines: to - floor + 1), newFile: newFile)
            }
        }
        return file
    }
}

private extension FileDiff {
    /// Whether any of `lines` falls outside every hunk.
    func hidesAny(of lines: ClosedRange<Int>, newLineCount: Int) -> Bool {
        var floor = 1
        for hunk in hunks {
            if floor < hunk.newLines.lowerBound, lines.overlaps(floor...(hunk.newLines.lowerBound - 1)) { return true }
            floor = max(floor, hunk.newLines.upperBound)
        }
        return floor <= newLineCount && lines.overlaps(floor...newLineCount)
    }

    /// The new line an old one is shown as, or for a removed line, the new line after it, or
    /// `endingAt` a range, the one before it.
    func newLine(forOld line: Int, endingAt: Bool = false) -> Int {
        for hunk in hunks {
            if line < hunk.oldLines.lowerBound { return line + hunk.newLines.lowerBound - hunk.oldLines.lowerBound }
            guard hunk.oldLines.contains(line) else { continue }
            var next = hunk.newLines.lowerBound
            for diffLine in hunk.lines {
                // An old line hiding formatting joined into a later row is shown as that row.
                if let old = diffLine.oldLine, old >= line { return diffLine.newLine ?? (endingAt ? next - 1 : next) }
                if let new = diffLine.newLine { next = new + 1 }
            }
        }
        guard let last = hunks.last else { return line }
        return line + last.newLines.upperBound - last.oldLines.upperBound
    }
}

private extension FileDefinitions {
    /// The definitions around `lines`, outermost first, ending with the innermost. One wholly
    /// within them, as a function a hunk adds, isn't around them.
    func chain(around lines: ClosedRange<Int>) -> [CodeDefinition] {
        let around = definitions.filter { definition in
            definition.lines.lowerBound <= lines.lowerBound && definition.lines.upperBound >= lines.upperBound
                && !(definition.lines.lowerBound >= lines.lowerBound && definition.lines.upperBound <= lines.upperBound)
        }
        // Outer first, as sorted; one with the same lines as the one before it adds nothing.
        var chain: [CodeDefinition] = []
        for definition in around {
            if chain.last?.lines == definition.lines { chain[chain.count - 1] = definition } else { chain.append(definition) }
        }
        return chain
    }
}

/// The lines a hunk adds, on the new side, and removes, on the old, and the new line its first
/// removal comes before.
private struct ChangedLines {
    var added: ClosedRange<Int>?
    var deleted: ClosedRange<Int>?
    var point: Int?

    init(_ hunk: Hunk) {
        var next = hunk.newLines.lowerBound
        for line in hunk.lines {
            switch line.kind {
            case .addition(let new): added = (added?.lowerBound ?? new)...new
            case .deletion(let old):
                deleted = (deleted?.lowerBound ?? old)...old
                if point == nil { point = next }
            case .context: break
            }
            if let new = line.newLine { next = new + 1 }
        }
    }
}

private enum ScopeGroup { case callable, type }

// Larger files aren't parsed whole for their scopes.
private let maximumCharacters = 1_000_000
// Crumbs longer than this are cut.
private let maximumCrumb = 48

/// Declarations that belong with the one definition they hold.
private let soleDeclarationTypes: Set<String> = ["type_declaration", "lexical_declaration", "variable_declaration"]

private let scopeCallables: Set<String> = [
    "function_declaration", "function_definition", "function_item", "method_declaration", "method_definition",
    "method", "singleton_method", "generator_function_declaration", "constructor_declaration", "init_declaration",
]

private let scopeTypes: Set<String> = [
    "class_declaration", "class_definition", "class", "module", "interface_declaration", "protocol_declaration",
    "struct_item", "enum_item", "trait_item", "impl_item", "mod_item", "struct_declaration", "enum_declaration",
    "record_declaration", "type_spec", "trait_definition", "object_definition", "abstract_class_declaration",
    "namespace_declaration", "namespace_definition", "internal_module", "class_specifier", "type_alias_declaration",
]

/// Whether a node is a definition a hunk can be inside, and of which kind.
private func scopeGroup(_ node: Node, language: String) -> ScopeGroup? {
    guard let type = node.nodeType else { return nil }
    if scopeCallables.contains(type) { return .callable }
    if scopeTypes.contains(type) { return .type }
    // A function assigned to a name, as scripts often define them.
    if type == "variable_declarator", let value = node.child(byFieldName: "value")?.nodeType,
       ["arrow_function", "function_expression", "function"].contains(value) {
        return .callable
    }
    // Terraform's resources, modules and the blocks inside them.
    if language == "hcl", type == "block" { return .type }
    return nil
}

/// The definition's first line up to the end of its name, without modifiers such as `export`
/// or `public`, whitespace squashed: `func (s *Server) Handle`, `class Store`, `impl Bridge for
/// Store`. One with no name, such as a Terraform block, keeps its whole first line.
private func crumb(of node: Node, source: NSString, callable: Bool) -> String {
    let start = node.range.location
    let lineEnd = source.rangeOfCharacter(from: .newlines, options: [], range: NSRange(location: start, length: source.length - start)).location
    let end = lineEnd == NSNotFound ? source.length : lineEnd
    var stop = end
    if let name = nameNode(of: node), NSMaxRange(name.range) <= end { stop = NSMaxRange(name.range) }
    var words = source.substring(with: NSRange(location: start, length: stop - start)).split(whereSeparator: \.isWhitespace).map(String.init)
    while let first = words.first, words.count > 1, modifiers.contains(first) || first.hasPrefix("pub(") || first.hasPrefix("@") { words.removeFirst() }
    var text = words.joined(separator: " ")
    if stop == end {
        while let last = text.last, "{(:=".contains(last) || last == " " { text.removeLast() }
    }
    // A Go type's `type` keyword is its declaration's.
    if node.nodeType == "type_spec" { text = "type " + text }
    if callable, !text.contains(" ") { text += "()" }
    return text.count > maximumCrumb ? String(text.prefix(maximumCrumb - 1)) + "…" : text
}

private let modifiers: Set<String> = [
    "export", "default", "declare", "public", "private", "protected", "internal", "fileprivate", "open", "static",
    "async", "abstract", "final", "override", "pub", "virtual", "sealed", "partial", "inline", "extern", "readonly",
    "const", "let", "var", "unsafe", "mutating", "nonmutating", "convenience", "required",
]

/// The node naming a definition: its `name` field, through C's declarators.
private func nameNode(of node: Node) -> Node? {
    var current = node
    for _ in 0..<4 {
        if let name = current.child(byFieldName: "name") { return name }
        guard let declarator = current.child(byFieldName: "declarator") else { return nil }
        if declarator.childCount == 0 { return declarator }
        current = declarator
    }
    return nil
}

/// The definition's kind in words, from the keyword its crumb starts with where it has one.
private func noun(of crumb: String, group: ScopeGroup) -> String {
    let keyword = crumb.split(separator: " ").first.map(String.init) ?? ""
    switch keyword {
    case "class", "struct", "enum", "interface", "trait", "protocol", "extension", "module", "namespace", "type", "record", "object":
        return keyword
    case "impl": return "impl block"
    case "mod": return "module"
    default: return group == .callable ? "function" : "block"
    }
}
