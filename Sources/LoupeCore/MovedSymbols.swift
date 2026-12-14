import Foundation
import SwiftTreeSitter

/// The functions, methods and types a diff moved, within a file or between its files, or
/// renamed, so a refactor reads as what it did rather than as blocks of red and green.
///
/// A definition is a candidate when the diff removes nearly all of its lines (old side) or adds
/// them (new side), its first line included, and it has enough code to tell apart. Each is
/// fingerprinted from the tree-sitter tokens of its hunk's side, comments and whitespace left
/// out and its own name masked, so a rename keeps the fingerprint. Removed and added candidates
/// of one language family and kind are paired: the same fingerprint once on each side first,
/// then bodies near enough alike by their token 4-grams, a pair taken only when it clearly beats
/// every rival of either end. A tie, or the same body more than once on a side, matches
/// nothing, as a wrong "moved from" is worse than none. A larger symbol matches first and takes
/// what's inside it along.
///
/// A new function left unmatched can instead have been extracted from code the diff removed
/// inside a definition it kept. Its tokens are compared with local names masked, as such code is
/// often split up and its variables renamed on the way, and it's taken from the removed code most
/// of it came from, when that clearly beats every other.
public struct MovedSymbols: Sendable {
    public let moves: [SymbolMove]
    private let marks: [String: [MoveMark]]

    public static let none = MovedSymbols(moves: [], marks: [:])

    public init(files: [FileDiff]) {
        let found = candidates(in: files)
        guard let found else {
            self = .none
            return
        }
        let matched = match(found.candidates)
        var moves = matched.map { pair in
            SymbolMove(from: end(of: found.candidates[pair.from], in: files), to: end(of: found.candidates[pair.to], in: files), isExact: pair.exact, isInPlace: pair.inPlace, edits: edits(found.candidates[pair.from], found.candidates[pair.to], in: files))
        }
        moves += extractions(found, besides: matched, in: files)
        var marks: [String: [MoveMark]] = [:]
        for move in moves {
            marks[move.to.anchor.path, default: []].append(MoveMark(move, side: .right))
            marks[move.from.anchor.path, default: []].append(MoveMark(move, side: .left))
        }
        self.init(moves: moves, marks: marks)
    }

    private init(moves: [SymbolMove], marks: [String: [MoveMark]]) {
        self.moves = moves
        self.marks = marks
    }

    /// The ends of moves in the file the diff shows at `path`, on either side.
    public func marks(in path: String) -> [MoveMark] {
        marks[path] ?? []
    }
}

/// A symbol the diff removed in one place and added in another, or under another name.
public struct SymbolMove: Sendable, Equatable {
    public struct End: Sendable, Equatable {
        /// Its first line, on the side of the diff it's on.
        public let anchor: DiffAnchor
        /// Where it is on its side: a renamed file's old side is at its old path.
        public let shownPath: String
        public let name: String
        public let lines: ClosedRange<Int>
    }

    public let from: End
    public let to: End
    /// The bodies' tokens are the same, the name aside.
    public let isExact: Bool
    /// Removed and added where they sit beside each other: renamed, not moved.
    public let isInPlace: Bool
    /// Pulled out of code removed from inside `from`, which the diff kept.
    public let isExtracted: Bool
    /// The lines on each side the move carried over unchanged; empty when the bodies are too
    /// long to compare line by line.
    public let kept: (old: Set<Int>, new: Set<Int>)

    public var isRenamed: Bool { from.name != to.name }

    init(from: End, to: End, isExact: Bool, isInPlace: Bool, edits: (old: Set<Int>, new: Set<Int>)) {
        self.from = from
        self.to = to
        self.isExact = isExact
        self.isInPlace = isInPlace
        isExtracted = false
        // Body offsets become line numbers on each side.
        kept = (Set(edits.old.map { $0 + from.lines.lowerBound }), Set(edits.new.map { $0 + to.lines.lowerBound }))
    }

    init(extractedFrom from: End, to: End, kept: (old: Set<Int>, new: Set<Int>)) {
        self.from = from
        self.to = to
        isExact = false
        isInPlace = false
        isExtracted = true
        self.kept = kept
    }

    public static func == (lhs: SymbolMove, rhs: SymbolMove) -> Bool {
        lhs.from == rhs.from && lhs.to == rhs.to && lhs.isExact == rhs.isExact && lhs.isInPlace == rhs.isInPlace && lhs.isExtracted == rhs.isExtracted && lhs.kept == rhs.kept
    }
}

/// One end of a move, as the file it's in shows it: a note on the symbol's first line saying
/// where the other end is, and the lines that only moved.
public struct MoveMark: Sendable, Equatable {
    public let side: DiffAnchor.Side
    /// The symbol's first line, which carries the note.
    public let line: Int
    /// Such as "Moved from path/to/file.go:12 · renamed from oldName".
    public let note: String
    /// The part of the note naming the other end's place, if it names one.
    public let location: String?
    public let help: String
    /// The other end's first line.
    public let target: DiffAnchor
    /// Lines on this side carried over unchanged.
    public let kept: Set<Int>

    init(_ move: SymbolMove, side: DiffAnchor.Side) {
        let (here, there) = side == .right ? (move.to, move.from) : (move.from, move.to)
        self.side = side
        line = here.lines.lowerBound
        target = there.anchor
        kept = side == .right ? move.kept.new : move.kept.old
        let sameFile = here.anchor.path == there.anchor.path
        let place = sameFile ? "line \(there.lines.lowerBound)" : "\(there.shownPath):\(there.lines.lowerBound)"
        let direction = side == .right ? "from" : "to"
        if move.isInPlace {
            note = "Renamed \(direction) \(there.name)"
            location = nil
        } else if move.isExtracted {
            let preposition = side == .right ? "from" : there.name.isEmpty ? "to" : "into"
            note = "Extracted \(preposition) " + (there.name.isEmpty ? place : "\(there.name) at \(place)")
            location = place
        } else {
            let naming = if !move.isRenamed || there.name.isEmpty { "" } else if here.name.isEmpty { " · named \(there.name)" } else { " · renamed \(direction) \(there.name)" }
            note = "Moved \(direction) \(place)" + naming
            location = place
        }
        help = side == .right ? "Show where this came from" : "Show where this went"
    }
}

// Candidates need this many lines with code and tokens, so getters and stubs never match.
private let minimumLines = 3
private let minimumTokens = 40
// The share of a candidate's lines with code the diff must remove or add, in fifths.
private let minimumChangedFifths = 4
// Similarity matches need bodies this large, of sizes this close.
private let minimumSimilarTokens = 60
private let sizeRatio = 1.5
// Pairs further apart in size can't come within the margin of a match, so aren't rivals.
private let rivalRatio = 2.0
private let sameNameSimilarity = 0.7
private let renamedSimilarity = 0.85
private let margin = 0.1
private let similarityFloor = 0.4
// Work is bounded: past these, nothing matches rather than risk an unseen rival.
private let maximumParsedLines = 300_000
private let maximumCandidates = 5_000
private let maximumPairs = 60_000
private let maximumComparedLines = 4_000
private let maximumCutLines = 20
// The share of a new function's masked 4-grams that must come from one place's removed code.
private let extractedShare = 0.35

private struct Candidate {
    let file: Int
    let side: DiffAnchor.Side
    /// Its language family and kind: a function can become a method, never a class.
    let group: String
    let name: String
    let lines: ClosedRange<Int>
    let tokens: Int
    let hash: UInt64
    let grams: Set<UInt64>
    /// Its 4-grams with local names masked, to find it in code it was extracted from.
    let looseGrams: Set<UInt64>
    /// On the old side, the new lines its removal sits between, to tell an edit in place.
    let at: ClosedRange<Int>?
    /// Each line's text, whitespace squashed, to find the lines that only moved.
    let body: [String]
    /// Its lines as written.
    let source: [String]
}

private struct Found {
    let candidates: [Candidate]
    let sources: [Source]
}

/// Code a hunk removed outside any candidate, which a new function may have been extracted from.
private struct Source {
    let file: Int
    let code: RemovedCode
}

/// Every candidate in the files and the removed code between them, or nil when there's too much
/// to match without missing a rival.
private func candidates(in files: [FileDiff]) -> Found? {
    let parsed = files.reduce(0) { $0 + $1.hunks.reduce(0) { $0 + $1.lines.count } }
    guard parsed <= maximumParsedLines else { return nil }
    var found: [Candidate] = []
    var sources: [Source] = []
    for (index, file) in files.enumerated() where !file.isBinary {
        guard let language = SyntaxLanguage(path: file.path), let grammar = Grammar.load(language) else { continue }
        let parser = Parser()
        guard (try? parser.setLanguage(grammar.language)) != nil else { continue }
        let family = ["javascript", "jsx", "typescript", "tsx"].contains(language.rawValue) ? "script" : language.rawValue
        for hunk in file.hunks {
            let context = enclosingLine(of: hunk)
            for side in HunkSide.both(of: hunk) where side.changedCount >= minimumLines {
                let parsed = side.candidates(parsedBy: parser, context: context, allowsJSX: ["javascript", "jsx", "tsx"].contains(language.rawValue))
                found += parsed.definitions.map { definition in
                    Candidate(file: index, side: side.side, group: family + "/" + definition.group, name: definition.name, lines: definition.lines, tokens: definition.tokens, hash: definition.hash, grams: definition.grams, looseGrams: definition.looseGrams, at: definition.at, body: definition.body, source: definition.source)
                }
                if let removed = parsed.removed { sources.append(Source(file: index, code: removed)) }
            }
        }
    }
    let removed = found.count { $0.side == .left }
    guard removed <= maximumCandidates, found.count - removed <= maximumCandidates else { return nil }
    return Found(candidates: found, sources: sources)
}

/// Pairs of removed and added candidates, by index, that are the same symbol.
private func match(_ candidates: [Candidate]) -> [(from: Int, to: Int, exact: Bool, inPlace: Bool)] {
    var consumed = Set<Int>()
    var excluded = Set<Int>()
    var matched: [(from: Int, to: Int, exact: Bool, inPlace: Bool)] = []

    func take(_ index: Int) {
        let taken = candidates[index]
        for (other, candidate) in candidates.enumerated() where candidate.file == taken.file && candidate.side == taken.side && taken.lines.contains(candidate.lines.lowerBound) && taken.lines.contains(candidate.lines.upperBound) {
            consumed.insert(other)
        }
    }
    func inPlace(_ from: Int, _ to: Int) -> Bool {
        let (old, new) = (candidates[from], candidates[to])
        guard old.file == new.file, let at = old.at else { return false }
        return at.lowerBound <= new.lines.upperBound + 1 && at.upperBound >= new.lines.lowerBound - 1
    }
    func accept(_ from: Int, _ to: Int, exact: Bool) -> Bool {
        let isInPlace = inPlace(from, to)
        // Removed and added where they were under the same name, or given one, is an edit.
        if isInPlace, candidates[from].name == candidates[to].name || candidates[from].name.isEmpty || candidates[to].name.isEmpty { return false }
        matched.append((from, to, exact, isInPlace))
        take(from)
        take(to)
        return true
    }

    // The same body once on each side, largest first.
    var exactGroups: [String: (removed: [Int], added: [Int], size: Int)] = [:]
    for (index, candidate) in candidates.enumerated() {
        let key = "\(candidate.group)/\(candidate.hash)"
        var group = exactGroups[key] ?? ([], [], 0)
        if candidate.side == .left { group.removed.append(index) } else { group.added.append(index) }
        group.size = max(group.size, candidate.tokens)
        exactGroups[key] = group
    }
    for group in exactGroups.values.sorted(by: { $0.size > $1.size }) {
        let removed = group.removed.filter { !consumed.contains($0) }
        let added = group.added.filter { !consumed.contains($0) }
        guard !removed.isEmpty, !added.isEmpty else { continue }
        if removed.count == 1, added.count == 1, accept(removed[0], added[0], exact: true) { continue }
        // Which copy went where is unknown, or it was edited in place.
        excluded.formUnion(removed + added)
    }

    // Bodies near enough alike. Every candidate left is compared, as a rival at least.
    struct Pair {
        let from: Int
        let to: Int
        let similarity: Double
        let matchable: Bool
    }
    func matchable(_ index: Int) -> Bool {
        !excluded.contains(index) && candidates[index].tokens >= minimumSimilarTokens
    }
    var buckets: [String: [Int]] = [:]
    for (index, candidate) in candidates.enumerated() where candidate.side == .left && !consumed.contains(index) {
        buckets[candidate.group, default: []].append(index)
    }
    var pairs: [Pair] = []
    var partners: [Int: [Int]] = [:]
    var compared = 0
    for (to, candidate) in candidates.enumerated() where candidate.side == .right && !consumed.contains(to) {
        for from in buckets[candidate.group] ?? [] {
            let sizes = (Double(candidates[from].tokens), Double(candidate.tokens))
            let ratio = max(sizes.0, sizes.1) / min(sizes.0, sizes.1)
            guard ratio <= rivalRatio else { continue }
            compared += 1
            // Past the limit a rival may go unseen, so no similarity match is made at all.
            guard compared <= maximumPairs else { return finish(matched, candidates) }
            let similarity = jaccard(candidates[from].grams, candidate.grams)
            guard similarity >= similarityFloor else { continue }
            partners[from, default: []].append(pairs.count)
            partners[to, default: []].append(pairs.count)
            pairs.append(Pair(from: from, to: to, similarity: similarity, matchable: matchable(from) && matchable(to) && ratio <= sizeRatio))
        }
    }
    func rival(of index: Int, besides pair: Int) -> Double {
        (partners[index] ?? []).reduce(0) { best, other in
            guard other != pair, !consumed.contains(pairs[other].from), !consumed.contains(pairs[other].to) else { return best }
            return max(best, pairs[other].similarity)
        }
    }
    let ranked = pairs.indices.sorted { pairs[$0].similarity != pairs[$1].similarity ? pairs[$0].similarity > pairs[$1].similarity : candidates[pairs[$0].to].tokens > candidates[pairs[$1].to].tokens }
    for index in ranked {
        let pair = pairs[index]
        guard pair.matchable, !consumed.contains(pair.from), !consumed.contains(pair.to) else { continue }
        // A function written inline has no name to have changed.
        let (fromName, toName) = (candidates[pair.from].name, candidates[pair.to].name)
        let needed = fromName == toName || fromName.isEmpty || toName.isEmpty ? sameNameSimilarity : renamedSimilarity
        guard pair.similarity >= needed,
              pair.similarity - max(rival(of: pair.from, besides: index), rival(of: pair.to, besides: index)) >= margin
        else { continue }
        _ = accept(pair.from, pair.to, exact: false)
    }
    return finish(matched, candidates)
}

/// The matches, less those inside another match at both ends: they moved with it.
private func finish(_ matched: [(from: Int, to: Int, exact: Bool, inPlace: Bool)], _ candidates: [Candidate]) -> [(from: Int, to: Int, exact: Bool, inPlace: Bool)] {
    func inside(_ inner: Int, _ outer: Int) -> Bool {
        let (a, b) = (candidates[inner], candidates[outer])
        return inner != outer && a.file == b.file && a.side == b.side && b.lines.contains(a.lines.lowerBound) && b.lines.contains(a.lines.upperBound)
    }
    return matched.filter { move in !matched.contains { inside(move.from, $0.from) && inside(move.to, $0.to) } }
}

/// New functions extracted from code removed inside definitions the diff kept, largest first,
/// each from the one place most of it came from when that clearly beats every other.
private func extractions(_ found: Found, besides matched: [(from: Int, to: Int, exact: Bool, inPlace: Bool)], in files: [FileDiff]) -> [SymbolMove] {
    let candidates = found.candidates
    var placed = matched.map { candidates[$0.to] }
    var noted = Set<DiffAnchor>()
    var moves: [SymbolMove] = []
    // A helper is extracted under a name; unnamed functions, such as tests' callbacks, are too
    // alike once local names are masked.
    let added = candidates.filter { $0.side == .right && $0.group.hasSuffix("/callable") && !$0.name.isEmpty && !$0.looseGrams.isEmpty }
    var holders: [UInt64: [Int]] = [:]
    for (index, source) in found.sources.enumerated() {
        for gram in source.code.grams.keys { holders[gram, default: []].append(index) }
    }
    for candidate in added.sorted(by: { $0.tokens > $1.tokens }) {
        guard !placed.contains(where: { $0.file == candidate.file && $0.lines.overlaps(candidate.lines) }) else { continue }
        var counts: [Int: Int] = [:]
        for gram in candidate.looseGrams {
            for source in holders[gram] ?? [] { counts[source, default: 0] += 1 }
        }
        // Code that defined the same name was rewritten or moved, not extracted.
        let shares = counts.filter { !found.sources[$0.key].code.named.contains { $0.name == candidate.name } }
            .mapValues { Double($0) / Double(candidate.looseGrams.count) }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        guard let best = shares.first?.key, shares[0].value >= extractedShare,
              shares[0].value - (shares.dropFirst().first?.value ?? 0) >= margin
        else { continue }
        let source = found.sources[best]
        let file = files[source.file]
        let kept = source.code.kept(by: candidate)
        // The note goes on the first line it came from: one carried over, or that more than a
        // stray 4-gram of it starts on.
        let shared = candidate.looseGrams.compactMap { source.code.grams[$0] }
        let starts = Dictionary(shared.map { ($0, 1) }, uniquingKeysWith: +).filter { $0.value > 1 }.keys
        let preferred = (kept.old.union(starts).min().map { [$0] } ?? []) + source.code.lines.map(\.number)
        guard let line = preferred.first(where: { !noted.contains(DiffAnchor(path: file.path, side: .left, line: $0)) }),
              let last = (Array(kept.old) + shared + [line]).max()
        else { continue }
        let anchor = DiffAnchor(path: file.path, side: .left, line: line)
        noted.insert(anchor)
        placed.append(candidate)
        var shownPath = file.path
        if case let .renamed(from, _) = file.change { shownPath = from }
        let from = SymbolMove.End(anchor: anchor, shownPath: shownPath, name: source.code.enclosing(line), lines: line...last)
        moves.append(SymbolMove(extractedFrom: from, to: end(of: candidate, in: files), kept: kept))
    }
    return moves
}

private func end(of candidate: Candidate, in files: [FileDiff]) -> SymbolMove.End {
    let file = files[candidate.file]
    var shownPath = file.path
    if candidate.side == .left, case let .renamed(from, _) = file.change { shownPath = from }
    return SymbolMove.End(anchor: DiffAnchor(path: file.path, side: candidate.side, line: candidate.lines.lowerBound), shownPath: shownPath, name: candidate.name, lines: candidate.lines)
}

/// The offsets of the lines in each body that the other has too, in order, and of runs of lines
/// that only reformat the other's, such as a call wrapped differently.
private func edits(_ from: Candidate, _ to: Candidate, in files: [FileDiff]) -> (old: Set<Int>, new: Set<Int>) {
    let (old, new) = (from.body, to.body)
    guard old.count + new.count <= maximumComparedLines else { return ([], []) }
    var keptOld = Set(old.indices)
    var keptNew = Set(new.indices)
    for change in new.difference(from: old) {
        switch change {
        case .remove(let offset, _, _): keptOld.remove(offset)
        case .insert(let offset, _, _): keptNew.remove(offset)
        }
    }
    var gaps: [(old: Range<Int>, new: Range<Int>)] = []
    var next = (old: 0, new: 0)
    for kept in Array(zip(keptOld.sorted(), keptNew.sorted())) + [(old.count, new.count)] {
        if kept.0 > next.old, kept.1 > next.new { gaps.append((next.old..<kept.0, next.new..<kept.1)) }
        next = (kept.0 + 1, kept.1 + 1)
    }
    let (oldPath, newPath) = (files[from.file].path, files[to.file].path)
    func reformatted(_ old: Range<Int>, _ new: Range<Int>) -> Bool {
        reformats(new, of: to.source, as: Array(from.source[old]), path: newPath) || reformats(old, of: from.source, as: Array(to.source[new]), path: oldPath)
    }
    // A run can start or end with a real edit the line match left in it, so its longest
    // reformatted start and end count too.
    for gap in gaps {
        var rest = gap
        if let cut = cuts(rest, fromStart: true).first(where: { reformatted(rest.old.lowerBound..<$0.old, rest.new.lowerBound..<$0.new) }) {
            keptOld.formUnion(rest.old.lowerBound..<cut.old)
            keptNew.formUnion(rest.new.lowerBound..<cut.new)
            rest = (cut.old..<rest.old.upperBound, cut.new..<rest.new.upperBound)
        }
        if let cut = cuts(rest, fromStart: false).first(where: { reformatted($0.old..<rest.old.upperBound, $0.new..<rest.new.upperBound) }) {
            keptOld.formUnion(cut.old..<rest.old.upperBound)
            keptNew.formUnion(cut.new..<rest.new.upperBound)
        }
    }
    return (keptOld, keptNew)
}

/// Places to cut a run into a start and an end, the longest start first, or the longest end.
private func cuts(_ run: (old: Range<Int>, new: Range<Int>), fromStart: Bool) -> [(old: Int, new: Int)] {
    // A long run is only compared whole.
    guard run.old.count <= maximumCutLines, run.new.count <= maximumCutLines else { return fromStart ? [(run.old.upperBound, run.new.upperBound)] : [] }
    let olds = fromStart ? Array(run.old.map { $0 + 1 }.reversed()) : Array(run.old)
    let news = fromStart ? Array(run.new.map { $0 + 1 }.reversed()) : Array(run.new)
    return olds.flatMap { old in news.map { (old, $0) } }
}

private func jaccard(_ a: Set<UInt64>, _ b: Set<UInt64>) -> Double {
    let union = a.union(b).count
    return union == 0 ? 0 : Double(a.intersection(b).count) / Double(union)
}

/// One side of a hunk: its code, as the highlighter parses it, and each line's number on the
/// side and whether the diff changed it.
private struct HunkSide {
    struct Line {
        let number: Int
        let changed: Bool
        /// On the old side, the new line the next line of the new side would be.
        let nextNew: Int
        let text: String
    }

    let side: DiffAnchor.Side
    var code: SyntaxPlan.Side
    var lines: [Line] = []

    var changedCount: Int { lines.count(where: \.changed) }

    static func both(of hunk: Hunk) -> [HunkSide] {
        var old = HunkSide(side: .left, code: SyntaxPlan.Side())
        var new = HunkSide(side: .right, code: SyntaxPlan.Side())
        var nextNew = hunk.newStart
        for line in hunk.lines {
            if let number = line.oldLine { old.append(Line(number: number, changed: line.isDeletion, nextNew: nextNew, text: line.text)) }
            if let number = line.newLine {
                new.append(Line(number: number, changed: line.isAddition, nextNew: number, text: line.text))
                nextNew = number + 1
            }
        }
        return [old, new]
    }

    mutating func append(_ line: Line) {
        lines.append(line)
        code.append(line.text, mappedTo: nil, length: 0)
    }

    /// The definitions on this side the diff nearly all changed, from parsing it alone, led by
    /// the line git names as enclosing it, which puts a hunk inside a class back in it, and for
    /// JSX inside an element, which puts a hunk of attributes back in one. Any parsed with
    /// errors in it are left out, as a fragment can read as something it isn't. On the old side,
    /// also the code removed outside them.
    func candidates(parsedBy parser: Parser, context: String?, allowsJSX: Bool) -> (definitions: [Definition], removed: RemovedCode?) {
        let balanced = code.balanced
        let text = balanced.text + balanced.trailer
        var parses = [parse(text, rowOffset: 0, parsedBy: parser)]
        if let context { parses.append(parse(context + "\n" + text, rowOffset: 1, parsedBy: parser)) }
        if allowsJSX { parses.append(parse("<_\n" + text + "\n/>", rowOffset: 1, parsedBy: parser)) }
        var found: [Definition] = []
        for definition in parses.flatMap(\.definitions) where !definition.hasError && !found.contains(where: { $0.lines == definition.lines }) {
            found.append(definition)
        }
        guard side == .left else { return (found, nil) }
        let named = parses.flatMap(\.named).map { named in
            (lines: lines[max(named.rows.lowerBound, 0)].number...lines[min(named.rows.upperBound, lines.count - 1)].number, name: named.name)
        }
        return (found, removedCode(tokens: parses[0].tokens, outside: found.map(\.lines), named: named))
    }

    /// The tokens of lines removed outside `definitions`, with the definitions around them.
    private func removedCode(tokens: [Token], outside definitions: [ClosedRange<Int>], named: [(lines: ClosedRange<Int>, name: String)]) -> RemovedCode? {
        let rows = Set(lines.indices.filter { row in lines[row].changed && !definitions.contains { $0.contains(lines[row].number) } })
        let stream = tokens.filter { rows.contains($0.row) }
        guard stream.count >= minimumTokens else { return nil }
        var grams: [UInt64: Int] = [:]
        for index in 0..<(stream.count - 3) {
            let gram = stream[index..<(index + 4)].reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ $1.loose) &* 0x100_0000_01B3 }
            if grams[gram] == nil { grams[gram] = lines[stream[index].row].number }
        }
        let removed = rows.sorted().map { (number: lines[$0].number, body: lines[$0].text.split(whereSeparator: \.isWhitespace).joined(separator: " ")) }
        return RemovedCode(lines: removed, grams: grams, named: named)
    }

    private func parse(_ text: String, rowOffset: Int, parsedBy parser: Parser) -> (definitions: [Definition], tokens: [Token], named: [(rows: ClosedRange<Int>, name: String)]) {
        guard let tree = parser.parse(text), let root = tree.rootNode else { return ([], [], []) }
        let source = text as NSString
        var tokens: [Token] = []
        var nodes: [(node: Node, group: String)] = []
        let cursor = root.treeCursor
        walk: while let node = cursor.currentNode {
            let type = node.nodeType ?? ""
            let isComment = type.contains("comment")
            if !isComment, let group = definitionGroup(node) { nodes.append((node, group)) }
            // A string is one token, as some grammars leave its content out of the tree.
            let isToken = isComment || type.contains("string") || node.childCount == 0
            if !isToken, cursor.goToFirstChild() { continue }
            if !isComment, node.range.length > 0 {
                let value = source.substring(with: node.range).trimmingCharacters(in: .whitespacesAndNewlines)
                // A local name may be renamed when code is extracted, so it's masked for that.
                let isLocal = type == "identifier" && value.first.map { $0.isLowercase || $0 == "_" } == true
                if !value.isEmpty { tokens.append(Token(value, row: Int(node.pointRange.lowerBound.row) - rowOffset, location: node.range.location, isLocal: isLocal)) }
            }
            while !cursor.gotoNextSibling() {
                guard cursor.gotoParent() else { break walk }
            }
        }
        let wordRows = Set(tokens.filter(\.isWord).map(\.row))
        let definitions = nodes.compactMap { node, group in
            definition(node, group: group, tokens: tokens, wordRows: wordRows, rowOffset: rowOffset, source: source)
        }
        let named = nodes.compactMap { node, _ -> (rows: ClosedRange<Int>, name: String)? in
            let (first, last) = (Int(node.pointRange.lowerBound.row) - rowOffset, Int(node.pointRange.upperBound.row) - rowOffset)
            guard last >= 0, first < lines.count, let name = definitionName(node, in: source), !name.isEmpty else { return nil }
            return (first...last, name)
        }
        return (definitions, tokens, named)
    }

    private func definition(_ node: Node, group: String, tokens: [Token], wordRows: Set<Int>, rowOffset: Int, source: NSString) -> Definition? {
        let first = Int(node.pointRange.lowerBound.row) - rowOffset
        let end = node.pointRange.upperBound
        let last = Int(end.row) - rowOffset - (end.column == 0 && end.row > node.pointRange.lowerBound.row ? 1 : 0)
        // Wholly on the side's own lines, not the enclosing line or the closers after them.
        guard first >= 0, last < lines.count, lines[first].changed, let name = definitionName(node, in: source) else { return nil }
        let code = (first...last).filter(wordRows.contains)
        guard code.count >= minimumLines, code.count(where: { lines[$0].changed }) * 5 >= code.count * minimumChangedFifths else { return nil }
        // A function assigned to a name is fingerprinted without the name, to match it written
        // inline.
        let function = node.nodeType == "variable_declarator" ? node.child(byFieldName: "value") ?? node : node
        let start = tokens.partitioningIndex { $0.location >= function.range.location }
        let stop = tokens.partitioningIndex { $0.location >= NSMaxRange(function.range) }
        guard stop - start >= minimumTokens else { return nil }
        // Its own name, bare or quoted, is masked, so a rename keeps the body's fingerprint.
        let masked = name.isEmpty ? [] : Set([name, "\"\(name)\"", "'\(name)'", "`\(name)`"].map(fnv))
        let stream = tokens[start..<stop].map { masked.contains($0.hash) ? nameMark : $0.hash }
        var grams = Set<UInt64>()
        var looseGrams = Set<UInt64>()
        let loose = tokens[start..<stop].map(\.loose)
        for index in 0..<(stream.count - 3) {
            grams.insert(stream[index..<(index + 4)].reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ $1) &* 0x100_0000_01B3 })
            looseGrams.insert(loose[index..<(index + 4)].reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ $1) &* 0x100_0000_01B3 })
        }
        let at = side == .left ? (lines[first].nextNew - 1)...lines[last].nextNew : nil
        let source = lines[first...last].map(\.text)
        let body = source.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        return Definition(group: group, name: name, lines: lines[first].number...lines[last].number, tokens: stream.count, hash: stream.reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ $1) &* 0x100_0000_01B3 }, grams: grams, looseGrams: looseGrams, at: at, body: body, source: source, hasError: node.hasError)
    }
}

private struct Definition {
    let group: String
    let name: String
    let lines: ClosedRange<Int>
    let tokens: Int
    let hash: UInt64
    let grams: Set<UInt64>
    let looseGrams: Set<UInt64>
    let at: ClosedRange<Int>?
    let body: [String]
    let source: [String]
    let hasError: Bool
}

/// Lines a hunk removed outside any candidate, as code extracted into a new function may be.
private struct RemovedCode {
    /// Each line's number and its text, whitespace squashed.
    let lines: [(number: Int, body: String)]
    /// Its 4-grams with local names masked, and the line each first starts on.
    let grams: [UInt64: Int]
    /// The definitions on the old side around it, with the lines they span.
    let named: [(lines: ClosedRange<Int>, name: String)]

    /// The name of the innermost definition around `line`, or empty if none is known.
    func enclosing(_ line: Int) -> String {
        named.filter { $0.lines.contains(line) }.min { $0.lines.count < $1.lines.count }?.name ?? ""
    }

    /// The lines with code that `candidate` carried over unchanged, here and in it.
    func kept(by candidate: Candidate) -> (old: Set<Int>, new: Set<Int>) {
        func hasCode(_ text: String) -> Bool { text.contains { $0.isLetter || $0.isNumber } }
        let old = lines.filter { hasCode($0.body) }
        let new = candidate.body.indices.filter { hasCode(candidate.body[$0]) }
        var keptOld = Set(old.map(\.number))
        var keptNew = Set(new.map { $0 + candidate.lines.lowerBound })
        for change in new.map({ candidate.body[$0] }).difference(from: old.map(\.body)) {
            switch change {
            case .remove(let offset, _, _): keptOld.remove(old[offset].number)
            case .insert(let offset, _, _): keptNew.remove(new[offset] + candidate.lines.lowerBound)
            }
        }
        return (keptOld, keptNew)
    }
}

private struct Token {
    let hash: UInt64
    let row: Int
    let location: Int
    /// A name, keyword or number, which makes its line one with code.
    let isWord: Bool
    /// Its hash with a local name masked.
    let loose: UInt64

    init(_ value: String, row: Int, location: Int, isLocal: Bool) {
        hash = fnv(value)
        loose = isLocal ? nameMark : hash
        self.row = row
        self.location = location
        isWord = value.unicodeScalars.first.map { CharacterSet.alphanumerics.contains($0) || $0 == "_" } ?? false
    }
}

private let nameMark: UInt64 = 0x6E61_6D65

private func fnv(_ text: String) -> UInt64 {
    text.utf8.reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }
}

/// Whether a node defines something that can move, and of which kind.
private func definitionGroup(_ node: Node) -> String? {
    guard let type = node.nodeType else { return nil }
    if callableTypes.contains(type) { return "callable" }
    if typeTypes.contains(type) { return "type" }
    // A function assigned to a name, as scripts often define them.
    if type == "variable_declarator", let value = node.child(byFieldName: "value")?.nodeType, functionValueTypes.contains(value) {
        return "callable"
    }
    // A function written where it's used, such as a handler passed inline, which can be pulled
    // out into a named one or back.
    if functionValueTypes.contains(type), node.parent?.nodeType != "variable_declarator" {
        return "callable"
    }
    return nil
}

private let functionValueTypes: Set<String> = ["arrow_function", "function_expression", "function"]

private let callableTypes: Set<String> = [
    "function_declaration", "function_definition", "function_item", "method_declaration", "method_definition",
    "method", "singleton_method", "generator_function_declaration", "constructor_declaration",
]

private let typeTypes: Set<String> = [
    "class_declaration", "class_definition", "class", "module", "interface_declaration", "protocol_declaration",
    "struct_item", "enum_item", "trait_item", "struct_declaration", "enum_declaration", "record_declaration",
    "type_spec", "trait_definition", "object_definition", "abstract_class_declaration",
]

/// A definition's name: its `name` field, through C's declarators, or its first identifier.
private func definitionName(_ node: Node, in source: NSString) -> String? {
    if let type = node.nodeType, functionValueTypes.contains(type) {
        return node.child(byFieldName: "name").map { source.substring(with: $0.range) } ?? ""
    }
    var current = node
    for _ in 0..<4 {
        if let name = current.child(byFieldName: "name") { return source.substring(with: name.range) }
        guard let declarator = current.child(byFieldName: "declarator") else { break }
        if declarator.childCount == 0 { return source.substring(with: declarator.range) }
        current = declarator
    }
    for index in 0..<node.namedChildCount {
        if let child = node.namedChild(at: index), child.nodeType?.hasSuffix("identifier") == true {
            return source.substring(with: child.range)
        }
    }
    return nil
}

private extension Array {
    /// The first index whose element satisfies `belongs`, for a predicate false then true.
    func partitioningIndex(where belongs: (Element) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let mid = (low + high) / 2
            if belongs(self[mid]) { high = mid } else { low = mid + 1 }
        }
        return low
    }
}
