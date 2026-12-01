import AppKit
import LoupeCore
import Testing

@MainActor
struct HunkScopesTests {
    @Test func aHunkHeaderNamesTheDefinitionsAroundItsChangesInPlaceOfGitsLine() throws {
        let (diff, newFile) = change("store.py", store, at: 14, removing: 1, adding: ["            f.write(data.strip())"], section: "def save(self, name, data):")
        let definitions = try #require(FileDefinitions(path: "store.py", text: newFile.joined(separator: "\n")))
        let scopes = diff.scopes(new: definitions, old: nil, newLineCount: newFile.count)

        let scope = try #require(scopes.only ?? nil)
        #expect(scope.crumbs == ["class Store", "def save"])
        #expect(scope.reveal == 9...17, "the method's first lines are hidden above the hunk")

        let rendered = RenderedDiff(file: diff, expandable: ExpandableContext(newLineCount: newFile.count), scopes: scopes)
        let header = text(ofRow: rendered.hunkRows[0], in: rendered)
        #expect(header.hasSuffix("@@ -11,7 +11,7 @@ class Store › def save    Show whole function"))
        #expect(!header.contains("def save(self"), "git's line gives way to the scope")
    }

    @Test func aHunkOutsideEveryDefinitionKeepsGitsLineAndOffersNothing() throws {
        let (diff, newFile) = change("store.py", store, at: 23, removing: 1, adding: ["VERSION = 3"], section: "class Store:")
        let definitions = try #require(FileDefinitions(path: "store.py", text: newFile.joined(separator: "\n")))
        let scopes = diff.scopes(new: definitions, old: nil, newLineCount: newFile.count)
        #expect(scopes == [nil])

        let rendered = RenderedDiff(file: diff, expandable: ExpandableContext(newLineCount: newFile.count), scopes: scopes)
        #expect(text(ofRow: rendered.hunkRows[0], in: rendered).hasSuffix("@@ -20,4 +20,4 @@ class Store:"))
        #expect(!rendered.text.string.contains("Show whole"))
    }

    @Test func showingTheWholeFunctionRevealsExactlyItsLinesAndThenTheButtonGoes() throws {
        let (diff, newFile) = change("store.py", store, at: 14, removing: 1, adding: ["            f.write(data.strip())"])
        let definitions = try #require(FileDefinitions(path: "store.py", text: newFile.joined(separator: "\n")))
        let reveal = try #require(diff.scopes(new: definitions, old: nil, newLineCount: newFile.count).only??.reveal)

        let shown = diff.revealing(reveal, newFile: newFile)
        let hunk = try #require(shown.hunks.only)
        #expect(hunk.newLines == 9..<18, "from `def save` to its `return`, and no further")
        #expect(hunk.lines.first?.text == "    def save(self, name, data):")
        #expect(hunk.header == "@@ -9,9 +9,9 @@")

        let scopes = shown.scopes(new: definitions, old: nil, newLineCount: newFile.count)
        #expect(scopes.only??.crumbs == ["class Store", "def save"])
        #expect(scopes.only??.reveal == nil, "it all shows")
        let rendered = RenderedDiff(file: shown, expandable: ExpandableContext(newLineCount: newFile.count), scopes: scopes)
        #expect(text(ofRow: rendered.hunkRows[0], in: rendered).hasSuffix("@@ class Store › def save"))
    }

    @Test func revealingAFunctionJoinsTheHunksInsideIt() throws {
        let old = ["package steps", "", "func run() {"] + (1...20).map { "\tstep(\($0))" } + ["}", "", "func other() {}"]
        let (top, _) = change("steps.go", old, at: 6, removing: 1, adding: ["\tstep(30)"])
        var (diff, newFile) = change("steps.go", old, at: 20, removing: 1, adding: ["\tstep(170)"])
        diff.hunks.insert(top.hunks[0], at: 0)
        newFile[5] = "\tstep(30)"
        let definitions = try #require(FileDefinitions(path: "steps.go", text: newFile.joined(separator: "\n")))
        #expect(diff.hunks.map(\.newLines) == [3..<10, 17..<24])

        let scopes = diff.scopes(new: definitions, old: nil, newLineCount: newFile.count)
        #expect(scopes.map { $0?.reveal } == [3...24, 3...24])
        let shown = diff.revealing(3...24, newFile: newFile)
        #expect(shown.hunks.map(\.newLines) == [3..<25], "the gap between them closed, and the closing brace shown")
        #expect(shown.hunks[0].lines.filter { $0.newLine != nil }.map(\.text) == Array(newFile[2..<24]))
    }

    @Test func aHunkThatOnlyRemovesLinesIsPlacedByTheOldFile() throws {
        // The method's last line goes, so its end on the new side is above where the line was.
        let (diff, newFile) = change("store.py", store, at: 17, removing: 1, adding: [])
        let new = try #require(FileDefinitions(path: "store.py", text: newFile.joined(separator: "\n")))
        let old = try #require(FileDefinitions(path: "store.py", text: store.joined(separator: "\n")))

        let scope = try #require(diff.scopes(new: new, old: old, newLineCount: newFile.count).only ?? nil)
        #expect(scope.crumbs == ["class Store", "def save"])
        #expect(scope.reveal == 9...16, "the method as the new file has it")
        #expect(diff.revealing(9...16, newFile: newFile).hunks.only?.newLines == 9..<20)

        // Without the old file, only the class is known to be around where the line was.
        #expect(diff.scopes(new: new, old: nil, newLineCount: newFile.count).only??.crumbs == ["class Store"])
    }

    @Test func crumbsAreTheLanguagesOwnWordsAndName() throws {
        let go = """
            package server

            type Server struct {
            \tname string
            }

            func (s *Server) Handle(w Writer, r *Request) {
            \tw.Write(s.name)
            }
            """
        let goCrumbs = try crumbs(in: "server.go", go)
        #expect(goCrumbs == ["type Server", "func (s *Server) Handle"])
        let script = """
            export class Store {
              async save(name: string): Promise<void> {
                return
              }
            }

            export const load = async (name: string) => {
              return name
            }
            """
        let scriptCrumbs = try crumbs(in: "store.ts", script)
        #expect(scriptCrumbs == ["class Store", "save()", "load()"])
        let terraform = """
            resource "aws_s3_bucket" "logs" {
              lifecycle {
                prevent_destroy = true
              }
            }
            """
        let terraformCrumbs = try crumbs(in: "main.tf", terraform)
        #expect(terraformCrumbs == ["resource \"aws_s3_bucket\" \"logs\"", "lifecycle"])
    }

    @Test func clickingShowWholeFunctionAsksForItsLinesAndItsFirstLineTakesTheHeadersPlace() throws {
        let old = store + (24...80).map { "# line \($0)" }
        let edits = [(1, "import os, sys"), (14, "            f.write(data.strip())"), (60, "# changed")]
        var lines = old
        for (line, text) in edits { lines[line - 1] = text }
        let file = FileDiff(path: "store.py", change: .modified, isBinary: false, hunks: edits.map { line, text in
            change("store.py", old, at: line, removing: 1, adding: [text]).diff.hunks[0]
        })
        let definitions = try #require(FileDefinitions(path: "store.py", text: lines.joined(separator: "\n")))
        let expandable = ExpandableContext(newLineCount: lines.count)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 900, height: 300))
        let view = DiffTextView.make()
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
        scroll.documentView = view
        view.show(RenderedDiff(file: file, expandable: expandable, scopes: file.scopes(new: definitions, old: nil, newLineCount: lines.count)))
        // Laid out as drawing it would.
        view.layoutManager?.ensureLayout(for: try #require(view.textContainer))
        var asked: [ClosedRange<Int>] = []
        view.onRevealScope = { asked.append($0) }

        // The second hunk's header sits 100pt down the view when its button is clicked.
        let header = try #require(view.rendered).hunkRows[1]
        view.scroll(NSPoint(x: 0, y: try top(ofRow: header, in: view) - 100))
        try click("Show whole function", onRow: header, in: view)
        #expect(asked == [9...17])

        let shown = file.revealing(asked[0], newFile: lines)
        view.show(RenderedDiff(file: shown, expandable: expandable, scopes: shown.scopes(new: definitions, old: nil, newLineCount: lines.count)), keepingPlace: true)
        let rendered = try #require(view.rendered)
        let start = try #require(rendered.row(of: DiffAnchor(path: "store.py", side: .right, line: 9)))
        let held = try top(ofRow: start, in: view) - view.visibleRect.minY
        #expect(held == 100, "the method's first line is where the header was")
    }
}

/// A store in Python, a class around its methods, with a constant after it.
private let store = """
    import os


    class Store:
        def __init__(self, root):
            self.root = root
            self.saved = 0

        def save(self, name, data):
            path = os.path.join(self.root, name)
            if not data:
                return None
            with open(path, "w") as f:
                f.write(data)
            self.saved += 1
            self.log(name)
            return path

        def log(self, name):
            print(name)


    VERSION = 2
    """.components(separatedBy: "\n")

/// The diff of `old` with `count` lines from `line` replaced by `adding`, as git gives it: one
/// hunk with three lines of context either side, `section` after its ranges. With the new file.
private func change(_ path: String, _ old: [String], at line: Int, removing count: Int, adding: [String], section: String = "") -> (diff: FileDiff, newFile: [String]) {
    var new = old
    new.replaceSubrange((line - 1)..<(line - 1 + count), with: adding)
    let shift = adding.count - count
    let before = max(1, line - 3)..<line
    let after = (line + count)..<min(old.count + 1, line + count + 3)
    var lines = before.map { DiffLine(kind: .context(old: $0, new: $0), text: old[$0 - 1]) }
    lines += (line..<(line + count)).map { DiffLine(kind: .deletion(old: $0), text: old[$0 - 1]) }
    lines += adding.enumerated().map { DiffLine(kind: .addition(new: line + $0.offset), text: $0.element) }
    lines += after.map { DiffLine(kind: .context(old: $0, new: $0 + shift), text: old[$0 - 1]) }
    let oldCount = lines.count { $0.oldLine != nil }
    let newCount = lines.count { $0.newLine != nil }
    let header = "@@ -\(before.lowerBound),\(oldCount) +\(before.lowerBound),\(newCount) @@" + (section.isEmpty ? "" : " " + section)
    let hunk = Hunk(header: header, oldStart: before.lowerBound, newStart: before.lowerBound, lines: lines)
    return (FileDiff(path: path, change: .modified, isBinary: false, hunks: [hunk]), new)
}

/// The crumb of every definition in a file, outer first.
private func crumbs(in path: String, _ text: String) throws -> [String] {
    try #require(FileDefinitions(path: path, text: text)).definitions.map(\.crumb)
}

private func text(ofRow row: Int, in rendered: RenderedDiff) -> String {
    let end = row + 1 < rendered.rowStarts.count ? rendered.rowStarts[row + 1] - 1 : rendered.text.length
    return (rendered.text.string as NSString).substring(with: NSRange(location: rendered.rowStarts[row], length: end - rendered.rowStarts[row]))
}

@MainActor
private func top(ofRow row: Int, in view: DiffTextView) throws -> CGFloat {
    let layoutManager = try #require(view.layoutManager)
    let start = try #require(view.rendered).rowStarts[row]
    layoutManager.ensureLayout(forCharacterRange: NSRange(location: 0, length: start + 1))
    return layoutManager.lineFragmentRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: start), effectiveRange: nil).minY + view.textContainerOrigin.y
}

/// Sends a mouse down at the middle of `label` on the row, as a click arrives.
@MainActor
private func click(_ label: String, onRow row: Int, in view: DiffTextView) throws {
    let rendered = try #require(view.rendered)
    let layoutManager = try #require(view.layoutManager)
    let container = try #require(view.textContainer)
    let found = (rendered.text.string as NSString).range(of: label, range: NSRange(location: rendered.rowStarts[row], length: rendered.rowStarts[row + 1] - rendered.rowStarts[row]))
    let bounds = layoutManager.boundingRect(forGlyphRange: layoutManager.glyphRange(forCharacterRange: found, actualCharacterRange: nil), in: container)
    let point = view.convert(NSPoint(x: bounds.midX + view.textContainerOrigin.x, y: bounds.midY + view.textContainerOrigin.y), to: nil)
    let event = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    view.mouseDown(with: event)
}

private extension Array {
    /// The one element, or nil when there are none or several.
    var only: Element? { count == 1 ? first : nil }
}
