import AppKit
import LoupeCore
import Testing

@MainActor
struct MovedSymbolsTests {
    @Test func aFunctionMovedToAnotherFileSaysWhereItCameFromAndWentAndReadsAsUnchanged() throws {
        let files = Diff(parsing: modified("report.go", oldStart: 2, newStart: 2, """

             import "fmt"

            \(removed(summarize()))
            -
             func Print(s Summary) {
             \tfmt.Println(s.Rows, s.Total)
             }
            """) + added("summary.go", "package report\n\n" + summarize())).files
        let moves = MovedSymbols(files: files)

        let arrived = try #require(moves.marks(in: "summary.go").only)
        #expect(arrived.note == "Moved from report.go:5")
        #expect(arrived.line == 3)
        #expect(arrived.target == DiffAnchor(path: "report.go", side: .left, line: 5))
        let left = try #require(moves.marks(in: "report.go").only)
        #expect(left.note == "Moved to summary.go:3")
        #expect(left.target == DiffAnchor(path: "summary.go", side: .right, line: 3))

        // Every line of it only moved, so none keeps the added or removed tint.
        let rendered = RenderedDiff(file: try #require(files.last), moves: moves.marks(in: "summary.go"))
        #expect(rows(of: rendered, containing: "total += row.Count").map { $0.moved } == [true])
        #expect(rows(of: rendered, containing: "package report").map { $0.moved } == [false], "the file's own new lines are new")
        let declaration = try #require(rows(of: rendered, containing: "func summarize").only)
        #expect(declaration.text.hasSuffix("Moved from report.go:5"))
        #expect(declaration.moved)
    }

    @Test func aFunctionMovedWithinItsFileNamesTheLineItCameFrom() throws {
        let files = Diff(parsing: modified("report.go", oldStart: 1, newStart: 1, """
             package report

            \(removed(summarize()))
            -
             func Print(s Summary) {
             \tfmt.Println(s.Rows, s.Total)
             }
            +
            \(added(summarize()))
            """)).files
        let moves = MovedSymbols(files: files).marks(in: "report.go")

        #expect(moves.map(\.note).sorted() == ["Moved from line 3", "Moved to line 7"])
        #expect(moves.first { $0.side == .right }?.target == DiffAnchor(path: "report.go", side: .left, line: 3))
    }

    @Test func aRenameSaysWhatItWasCalledAsWellAsWhereItCameFrom() throws {
        let renamed = summarize().replacingOccurrences(of: "func summarize", with: "func Summarize")
        let moved = MovedSymbols(files: Diff(parsing: deleted("report.go", "package report\n\n" + summarize()) + added("summary/summary.go", "package summary\n\n" + renamed)).files)
        #expect(moved.marks(in: "summary/summary.go").map(\.note) == ["Moved from report.go:3 · renamed from summarize"])
        #expect(moved.marks(in: "report.go").map(\.note) == ["Moved to summary/summary.go:3 · renamed to Summarize"])

        // Removed and added in the same place, it was renamed rather than moved.
        let inPlace = MovedSymbols(files: Diff(parsing: modified("report.go", oldStart: 1, newStart: 1, """
             package report

            \(removed(summarize()))
            \(added(renamed))
            """)).files)
        #expect(inPlace.marks(in: "report.go").map(\.note).sorted() == ["Renamed from summarize", "Renamed to Summarize"])
    }

    @Test func aMovedFunctionKeepsItsColourOnlyOnTheLinesItsMoveChanged() throws {
        let edited = tally().replacingOccurrences(of: "\t\tif row.Weight < 0 {", with: "\t\tif row.Weight <= 0 {")
        let files = Diff(parsing: deleted("report.go", "package report\n\n" + tally()) + added("tally.go", "package report\n\n" + edited)).files
        let moves = MovedSymbols(files: files)
        #expect(moves.marks(in: "tally.go").map(\.note) == ["Moved from report.go:3"])

        let rendered = RenderedDiff(file: try #require(files.last), moves: moves.marks(in: "tally.go"))
        #expect(try #require(rows(of: rendered, containing: "row.Weight <= 0").only).moved == false)
        #expect(rows(of: rendered, containing: "weighted += row.Weight").map { $0.moved } == [true])
        #expect(rows(of: rendered, containing: "func tally").map { $0.moved } == [true])
        let old = RenderedDiff(file: try #require(files.first), moves: moves.marks(in: "report.go"))
        #expect(try #require(rows(of: old, containing: "row.Weight < 0").only).moved == false)
        #expect(rows(of: old, containing: "weighted += row.Weight").map { $0.moved } == [true])

        // The edited line keeps the added tint; the lines that only moved are muted.
        let view = DiffTextView.make()
        view.frame = NSRect(x: 0, y: 0, width: 1200, height: 700)
        view.appearance = NSAppearance(named: .aqua)
        view.show(rendered)
        // Laid out in full first, as that sizes the view to its rows.
        view.layoutManager?.ensureLayout(for: try #require(view.textContainer))
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        func tint(ofRowContaining needle: String) throws -> NSColor {
            let layoutManager = try #require(view.layoutManager)
            let index = (rendered.text.string as NSString).range(of: needle).location
            let rect = layoutManager.lineFragmentRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: index), effectiveRange: nil)
            let y = Int(rect.midY + view.textContainerOrigin.y)
            return try #require(bitmap.colorAt(x: bitmap.pixelsWide - 4, y: y * bitmap.pixelsHigh / Int(bitmap.size.height)))
        }
        let changed = try tint(ofRowContaining: "row.Weight <= 0")
        let moved = try tint(ofRowContaining: "weighted += row.Weight")
        let new = try tint(ofRowContaining: "package report")
        #expect(changed.greenComponent > changed.redComponent)
        #expect(moved.greenComponent > moved.redComponent, "still tinted, so it reads as part of the change")
        #expect(moved.redComponent > changed.redComponent, "but muted, nearer the background")
        #expect(new.greenComponent > new.redComponent && new.redComponent < moved.redComponent)
    }

    @Test func anInlineHandlerPulledOutIntoANamedFunctionSaysWhereItWent() throws {
        let diff = """
            diff --git a/profile-panel.tsx b/profile-panel.tsx
            --- a/profile-panel.tsx
            +++ b/profile-panel.tsx
            @@ -20,6 +20,32 @@ const ProfilePanel = ({ profile, onClose }: Props) => {
                 : fields;
             
            +  const save = async (values: Record<string, unknown>) => {
            +    setError(undefined);
            +
            +    try {
            +      await updateProfile({
            +        variables: {
            +          input: {
            +            id: profile.id,
            +            name: nameField ? String(values[nameField.name] ?? '') : '',
            +            // The server wants every field as a flat list of strings.
            +            fields: Object.entries(values).map(([key, value]) => ({
            +              key,
            +              value: value === null || value === undefined ? '' : String(value),
            +            })),
            +          },
            +        },
            +        refetchQueries: kind === 'team' ? ['TeamMembers'] : [],
            +      });
            +
            +      notify('Profile updated');
            +      refresh();
            +      onClose();
            +    } catch (e) {
            +      setError(messageOf(e) || 'The profile could not be saved.');
            +    }
            +  };
            +
               return (
                 <Panel isOpen={isOpen} onClose={onClose}>
                   <Form
            @@ -40,34 +66,7 @@ const ProfilePanel = ({ profile, onClose }: Props) => {
                     fields={fields}
                     title="Edit profile"
            -        onSubmit={async (values) => {
            -          setError(undefined);
            -
            -          try {
            -            await updateProfile({
            -              variables: {
            -                input: {
            -                  id: profile.id,
            -                  name: nameField
            -                    ? String(values[nameField.name] ?? '')
            -                    : '',
            -                  // The server wants every field as a flat list of strings.
            -                  fields: Object.entries(values).map(([key, value]) => ({
            -                    key,
            -                    value:
            -                      value === null || value === undefined ? '' : String(value),
            -                  })),
            -                },
            -              },
            -            });
            -
            -            notify('Profile updated');
            -            refresh();
            -            onClose();
            -          } catch (e) {
            -            setError(messageOf(e) || 'The profile could not be saved.');
            -          }
            -        }}
            +        onSubmit={save}
                   />
                 </Panel>
               );

            """
        let moves = MovedSymbols(files: Diff(parsing: diff).files).marks(in: "profile-panel.tsx")

        #expect(moves.map(\.note).sorted() == ["Moved from line 42", "Moved to line 22 · named save"])
        // Lines only wrapped differently count as moved; the added refetch doesn't.
        let named = try #require(moves.first { $0.side == .right })
        let inline = try #require(moves.first { $0.side == .left })
        #expect(named.kept.isSuperset(of: [30, 34]))
        #expect(!named.kept.contains(38))
        #expect(inline.kept.isSuperset(of: [50, 51, 52, 56, 57]))
    }

    @Test func aHelperExtractedFromAFunctionSaysWhereItCameFromAndMutesWhatItCarriedOver() throws {
        let files = Diff(parsing: modified("server.go", oldStart: 1, newStart: 1, extractedName(oldHelper: []))).files
        let marks = MovedSymbols(files: files).marks(in: "server.go")

        #expect(marks.map(\.note).sorted() == ["Extracted from Handle at line 4", "Extracted into nameOf at line 13"])
        #expect(marks.first { $0.side == .right }?.line == 13)
        #expect(marks.first { $0.side == .left }?.target == DiffAnchor(path: "server.go", side: .right, line: 13))

        // Lines carried over as they were are muted at both ends; the rest kept their colour.
        let rendered = RenderedDiff(file: try #require(files.only), moves: marks)
        #expect(rows(of: rendered, containing: "if len(name) > 64").map(\.moved) == [true, true])
        #expect(rows(of: rendered, containing: "errors.New(\"a name is needed\")").map(\.moved) == [false])
        #expect(rows(of: rendered, containing: "name, err := nameOf(r)").map(\.moved) == [false])
    }

    @Test func aFunctionRewrittenUnderTheNameOfOneTheDiffRemovedIsntCalledExtracted() throws {
        let files = Diff(parsing: modified("server.go", oldStart: 1, newStart: 1, extractedName(oldHelper: [
            "-",
            "-func nameOf(r *http.Request) string { return r.URL.Query().Get(\"name\") }",
        ]))).files
        #expect(MovedSymbols(files: files).moves.isEmpty)
    }

    @Test func aBodyAddedTwiceOrRemovedTwiceMatchesNothing() throws {
        let twoCopies = MovedSymbols(files: Diff(parsing: deleted("report.go", "package report\n\n" + summarize()) + added("a.go", "package report\n\n" + summarize()) + added("b.go", "package report\n\n" + summarize())).files)
        #expect(twoCopies.moves.isEmpty)

        let twoOriginals = MovedSymbols(files: Diff(parsing: deleted("a.go", "package report\n\n" + summarize()) + deleted("b.go", "package report\n\n" + summarize()) + added("report.go", "package report\n\n" + summarize())).files)
        #expect(twoOriginals.moves.isEmpty)

        // Two edited copies as near as each other to the original: which is the move is unknown.
        let first = tally().replacingOccurrences(of: "row.Weight < 0", with: "row.Weight <= 0")
        let second = tally().replacingOccurrences(of: "row.Weight < 0", with: "row.Weight < 1")
        let twoEdits = MovedSymbols(files: Diff(parsing: deleted("report.go", "package report\n\n" + tally()) + added("a.go", "package report\n\n" + first) + added("b.go", "package report\n\n" + second)).files)
        #expect(twoEdits.moves.isEmpty)
    }

    @Test func smallSymbolsArentMatched() throws {
        let getter = "func (r *Report) Name() string {\n\treturn r.name\n}\n"
        let moved = MovedSymbols(files: Diff(parsing: deleted("report.go", "package report\n\n" + getter) + added("name.go", "package report\n\n" + getter)).files)
        #expect(moved.moves.isEmpty)
    }

    @Test func clickingTheNoteGoesToTheOtherEnd() throws {
        let files = Diff(parsing: deleted("report.go", "package report\n\n" + summarize()) + added("summary.go", "package report\n\n" + summarize())).files
        let moves = MovedSymbols(files: files)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 1200, height: 400))
        let view = DiffTextView.make()
        view.frame = NSRect(x: 0, y: 0, width: 1200, height: 400)
        scroll.documentView = view
        view.show(RenderedDiff(file: try #require(files.last), moves: moves.marks(in: "summary.go")))
        view.layoutManager?.ensureLayout(for: try #require(view.textContainer))
        var went: [DiffAnchor] = []
        view.onMoveClick = { went.append($0) }

        try click("report.go:3", in: view)
        #expect(went == [DiffAnchor(path: "report.go", side: .left, line: 3)])

        // A copy of the code leaves the note out, as it does the line numbers.
        view.selectAll(nil)
        let board = NSPasteboard(name: NSPasteboard.Name("LoupeTests-\(UUID())"))
        _ = view.writeSelection(to: board, type: .string)
        #expect(board.string(forType: .string)?.contains("Moved from") == false)
    }
}

/// A function of enough code to be matched exactly, but too little to be matched as edited.
private func summarize() -> String {
    """
    func summarize(rows []Row) Summary {
    \ttotal := 0
    \tfor _, row := range rows {
    \t\tif row.Skipped {
    \t\t\tcontinue
    \t\t}
    \t\ttotal += row.Count
    \t}
    \treturn Summary{Rows: len(rows), Total: total}
    }

    """
}

/// A function large enough to be matched with an edit.
private func tally() -> String {
    """
    func tally(rows []Row, limit int) (int, float64, error) {
    \tcounted, weighted := 0, 0.0
    \tfor index, row := range rows {
    \t\tif index >= limit {
    \t\t\treturn counted, weighted, fmt.Errorf("more than %d rows", limit)
    \t\t}
    \t\tif row.Weight < 0 {
    \t\t\tcontinue
    \t\t}
    \t\tcounted++
    \t\tweighted += row.Weight * float64(row.Count)
    \t}
    \treturn counted, weighted, nil
    }

    """
}

private func removed(_ code: String) -> String {
    code.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map { "-" + $0 }.joined(separator: "\n")
}

private func added(_ code: String) -> String {
    code.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map { "+" + $0 }.joined(separator: "\n")
}

/// A modified file's diff with one hunk, its lines each led by its marker.
private func modified(_ path: String, oldStart: Int, newStart: Int, _ lines: String) -> String {
    let body = lines.split(separator: "\n", omittingEmptySubsequences: false)
    let old = body.count { !$0.hasPrefix("+") }
    let new = body.count { !$0.hasPrefix("-") }
    return "diff --git a/\(path) b/\(path)\n--- a/\(path)\n+++ b/\(path)\n@@ -\(oldStart),\(old) +\(newStart),\(new) @@\n\(lines)\n"
}

private func added(_ path: String, _ content: String) -> String {
    let lines = content.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
    return "diff --git a/\(path) b/\(path)\nnew file mode 100644\n--- /dev/null\n+++ b/\(path)\n@@ -0,0 +1,\(lines.count) @@\n" + lines.map { "+" + $0 + "\n" }.joined()
}

private func deleted(_ path: String, _ content: String) -> String {
    let lines = content.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
    return "diff --git a/\(path) b/\(path)\ndeleted file mode 100644\n--- a/\(path)\n+++ /dev/null\n@@ -1,\(lines.count) +0,0 @@\n" + lines.map { "-" + $0 + "\n" }.joined()
}

/// Each row whose text contains `needle`: its text and whether it reads as only moved.
private func rows(of rendered: RenderedDiff, containing needle: String) -> [(text: String, moved: Bool)] {
    let text = rendered.text.string as NSString
    return rendered.rowStarts.indices.compactMap { row in
        let end = row + 1 < rendered.rowStarts.count ? rendered.rowStarts[row + 1] - 1 : text.length
        let range = NSRange(location: rendered.rowStarts[row], length: end - rendered.rowStarts[row])
        let line = text.substring(with: range)
        guard line.contains(needle) else { return nil }
        return (line, rendered.text.attribute(.diffMoved, at: range.location, effectiveRange: nil) != nil)
    }
}

/// Sends a mouse down at the middle of `needle`, as a click arrives.
@MainActor
private func click(_ needle: String, in view: DiffTextView) throws {
    let rendered = try #require(view.rendered)
    let layoutManager = try #require(view.layoutManager)
    let container = try #require(view.textContainer)
    let found = (rendered.text.string as NSString).range(of: needle)
    let bounds = layoutManager.boundingRect(forGlyphRange: layoutManager.glyphRange(forCharacterRange: found, actualCharacterRange: nil), in: container)
    let point = view.convert(NSPoint(x: bounds.midX + view.textContainerOrigin.x, y: bounds.midY + view.textContainerOrigin.y), to: nil)
    let event = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    view.mouseDown(with: event)
}

private extension Array {
    /// The one element, or nil when there are none or several.
    var only: Element? { count == 1 ? first : nil }
}

/// Validation pulled out of a handler into `nameOf`, its request renamed and its errors returned,
/// with `oldHelper` removed lines after the handler.
private func extractedName(oldHelper: [String]) -> String {
    ([
        " package server",
        " ",
        " func Handle(w http.ResponseWriter, r *http.Request) {",
        "-\tname := r.URL.Query().Get(\"name\")",
        "-\tif name == \"\" {",
        "-\t\thttp.Error(w, \"a name is needed\", http.StatusBadRequest)",
        "-\t\treturn",
        "-\t}",
        "-\tif len(name) > 64 {",
        "-\t\thttp.Error(w, \"the name is too long\", http.StatusBadRequest)",
        "+\tname, err := nameOf(r)",
        "+\tif err != nil {",
        "+\t\thttp.Error(w, err.Error(), http.StatusBadRequest)",
        " \t\treturn",
        " \t}",
        " \tfmt.Fprintf(w, \"Hello, %s\", name)",
        " }",
    ] + oldHelper + [
        "+",
        "+// nameOf reads the name to greet, which must be short.",
        "+func nameOf(req *http.Request) (string, error) {",
        "+\tname := req.URL.Query().Get(\"name\")",
        "+\tif name == \"\" {",
        "+\t\treturn \"\", errors.New(\"a name is needed\")",
        "+\t}",
        "+\tif len(name) > 64 {",
        "+\t\treturn \"\", errors.New(\"the name is too long\")",
        "+\t}",
        "+\treturn name, nil",
        "+}",
    ]).joined(separator: "\n")
}
