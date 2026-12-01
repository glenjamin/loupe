@testable import LoupeFakeGitHub
import Foundation
import LoupeCore
import LoupeGit
import LoupeInbox
import LoupeModel
import LoupeStore
import Testing

@MainActor
struct FormattingTests {
    @Test func hidingWhitespaceHidesWhatOnlyReformatsCodeToo() async throws {
        let (app, pullRequest) = try await FormattingApp.pushPullRequest()
        let tab = try await app.open(pullRequest)
        await tab.setHidesWhitespace(true)

        // prettier's quotes, trailing commas and wrapping, and parentheses that group nothing.
        for path in ["quotes.ts", "parens.js"] {
            let file = try #require(tab.file(path))
            #expect(file.isWhitespaceOnly && file.hidesFormatting, "\(path) only reformats")
            #expect((file.additions, file.deletions) == (0, 0))
        }

        // gofmt's rewrapping, beside a real change: the rewrapped lines read as the head has them.
        let wrap = try #require(tab.file("wrap.go"))
        #expect(wrap.hidesFormatting)
        #expect(wrap.hunks.flatMap(\.lines).filter { $0.isAddition || $0.isDeletion }.map(\.text) == ["\tclose(done)"])
        let joined = try #require(wrap.hunks.flatMap(\.lines).first { $0.newLine == 13 })
        #expect(joined.kind == .context(old: 11, new: 13), "the call once over four lines, numbered by its last")
        #expect(joined.text == "\tlog(\"stopping\", now())")
        #expect(tab.diffStat(of: .all)?.additions == 1 + FormattingApp.visibleAdditions)
    }

    @Test func changesToCommentsStringsAndImportsStayAsDoBrokenFilesAndRealChanges() async throws {
        let (app, pullRequest) = try await FormattingApp.pushPullRequest()
        let tab = try await app.open(pullRequest)
        await tab.setHidesWhitespace(true)

        let expected: [String: (deleted: [String], added: [String])] = [
            "comment.ts": (["  // Retry, then give up.", "  return go('a');"], ["  // Retry then give up.", "  return go(\"a\");"]),
            "string.ts": (["export const label = 'Hello, world';"], ["export const label = \"Hello world\";"]),
            "imports.ts": (["import { b } from './b';", "import { a } from './a';"], ["import { a } from \"./a\";", "import { b } from \"./b\";"]),
            "broken.ts": (["export const x = call('a');"], ["export const x = call(\"a\");"]),
            "mixed.ts": (["  const x = call('one', 2);"], ["  const x = call(\"one\", 3);"]),
            "precedence.js": (["export const y = (a + b) * c;"], ["export const y = a + b * c;"]),
        ]
        for (path, lines) in expected {
            let file = try #require(tab.file(path))
            #expect(!file.hidesFormatting, "\(path) is left as it is")
            let shown = file.hunks.flatMap(\.lines)
            #expect(shown.filter(\.isDeletion).map(\.text) == lines.deleted, "\(path)")
            #expect(shown.filter(\.isAddition).map(\.text) == lines.added, "\(path)")
        }
    }

    @Test func showingWhitespaceShowsEveryChangeAgain() async throws {
        let (app, pullRequest) = try await FormattingApp.pushPullRequest()
        let tab = try await app.open(pullRequest)
        let plain = try #require(tab.diffStat(of: .all))
        await tab.setHidesWhitespace(true)
        #expect(tab.diffStat(of: .all) != plain)

        await tab.setHidesWhitespace(false)
        #expect(tab.diffStat(of: .all) == plain)
        let quotes = try #require(tab.file("quotes.ts"))
        #expect(!quotes.hidesFormatting && !quotes.isWhitespaceOnly)
        #expect(quotes.hunks.flatMap(\.lines).contains { $0.isDeletion && $0.text == "const names = ['ada', 'grace'];" })
    }

    @Test func threadsOnRewrappedLinesSitUnderTheRowsTheyBecame() async throws {
        let (app, pullRequest) = try await FormattingApp.pushPullRequest()
        let id = pullRequest.id
        // On the second of the four lines the call took, and on the call as it is now.
        let before = try await app.conversations.startThread(on: id, path: "wrap.go", line: 9, side: "LEFT", body: "Why wrap?")
        let after = try await app.conversations.startThread(on: id, path: "wrap.go", line: 13, body: "Better")
        let tab = try await app.open(pullRequest)
        await tab.setHidesWhitespace(true)

        let wrap = tab.expandedFile(try #require(tab.file("wrap.go")))
        let threads = try #require(tab.threads(on: wrap))
        #expect(Set(threads.anchored.map { "\($0.side.rawValue) \($0.line) \($0.threads.map(\.id))" }) == ["LEFT 11 \([before])", "RIGHT 13 \([after])"])
        #expect(threads.elsewhere.isEmpty)
        let rendered = RenderedDiff(file: wrap, blocks: [DiffBlock(id: "before", placement: .after(side: .left, line: 11), height: 40)])
        #expect(rendered.text(ofRow: try #require(rendered.blockRows["before"]) - 1).hasSuffix("log(\"stopping\", now())\n"))

        // A comment on the joined line goes on the head's line, which GitHub's diff adds.
        tab.startComment(at: DiffAnchor(path: "wrap.go", side: .right, line: 13))
        try #require(tab.threadActivity.newComment).draft.text = "Tidy"
        await tab.sendComment()
        let sent = await app.conversations.commentsReceived.last
        #expect(sent?.path == "wrap.go" && sent?.line == 13 && sent?.side == "RIGHT")
    }

    @Test func aRewrapIntoMoreLinesNumbersTheOldLineOnce() async throws {
        let (app, pullRequest) = try await FormattingApp.pushPullRequest()
        let thread = try await app.conversations.startThread(on: pullRequest.id, path: "spread.go", line: 4, side: "LEFT", body: "One line was fine")
        let tab = try await app.open(pullRequest)
        await tab.setHidesWhitespace(true)

        let spread = tab.expandedFile(try #require(tab.file("spread.go")))
        let rows = spread.hunks.flatMap(\.lines).filter { (4...9).contains($0.newLine ?? 0) }
        #expect(rows.map(\.oldLine) == Array(repeating: 4, count: 6), "the one old line spread over six rows")
        let threads = try #require(tab.threads(on: spread))
        #expect(threads.anchored.map { "\($0.side.rawValue) \($0.line) \($0.threads.map(\.id))" } == ["LEFT 4 \([thread])"])

        // Numbered on the first of its rows alone, and its thread under the last.
        let rendered = RenderedDiff(file: spread, blocks: [DiffBlock(id: "thread", placement: .after(side: .left, line: 4), height: 40)])
        let spreadRows = rendered.rowAnchors.indices.filter { rendered.rowAnchors[$0].map { (4...9).contains($0.line) } ?? false }
        let numbers = spreadRows.map { rendered.text(ofRow: $0).prefix { $0 != "\t" }.split(separator: " ") }
        #expect(numbers == [["4", "4"], ["5"], ["6"], ["7"], ["8"], ["9"]])
        #expect(rendered.text(ofRow: try #require(rendered.blockRows["thread"]) - 1).hasSuffix("\t)\n"))
    }
}

/// The threads app's models over a PR of one commit that reformats some files, changes others
/// in ways that only look like formatting, and makes a real change beside a reformat.
@MainActor
private enum FormattingApp {
    /// What the PR adds that hiding formatting leaves, besides `wrap.go`'s.
    static let visibleAdditions = 9

    static func pushPullRequest() async throws -> (ThreadsApp, PullRequestSummary) {
        let app = try await ThreadsApp()
        let repo = app.repo
        let listed = try #require(app.tabs.lists.pullRequests(in: .toReview).first)
        try await app.conversations.add(listed.id, number: listed.number)
        try await app.store.updateLocalRepos(saving: [LocalRepo(nameWithOwner: listed.repository, path: repo.checkout, verifiedAt: .now)])
        let branchPoint = try await repo.commit(files.mapValues(\.base), message: "Start")
        try await repo.push()
        try await repo.switchTo("feature", creatingFrom: "main")
        let head = try await repo.commit(files.mapValues(\.head), message: "Format")
        try await repo.push(asPullRequest: listed.number)
        try await app.github.edit(listed.id) { $0.headRefOid = head; $0.baseRefOid = branchPoint }
        await app.conversations.setHead(head, of: listed.id)
        await app.tabs.lists.refresh()
        return (app, try #require(app.tabs.lists.pullRequest(id: listed.id)))
    }

    private static let files: [String: (base: String, head: String)] = [
        "quotes.ts": (
            "const names = ['ada', 'grace'];\nexport function greet(name: string) {\n  return format('Hello', name)\n}\n",
            "const names = [\n  \"ada\",\n  \"grace\",\n];\nexport function greet(name: string) {\n  return format(\"Hello\", name);\n}\n"
        ),
        "parens.js": (
            "export const total = (a + b);\nexport function pick(x) {\n  return (x.value);\n}\n",
            "export const total = a + b;\nexport function pick(x) {\n  return x.value;\n}\n"
        ),
        "wrap.go": (
            lines([
                "package wrap", "", "func Run() error {", "\treturn send(ctx, \"report\", options, retries)", "}", "",
                "func Stop() {", "\tlog(", "\t\t\"stopping\",", "\t\tnow(),", "\t)", "\tflush()", "}",
            ]),
            lines([
                "package wrap", "", "func Run() error {", "\treturn send(", "\t\tctx,", "\t\t\"report\",", "\t\toptions,", "\t\tretries,", "\t)", "}", "",
                "func Stop() {", "\tlog(\"stopping\", now())", "\tflush()", "\tclose(done)", "}",
            ])
        ),
        "spread.go": (
            lines(["package spread", "", "func Run() error {", "\treturn send(ctx, \"report\", options, retries)", "}", "", "func Stop() {", "\tflush()", "}"]),
            lines([
                "package spread", "", "func Run() error {", "\treturn send(", "\t\tctx,", "\t\t\"report\",", "\t\toptions,", "\t\tretries,", "\t)", "}", "",
                "// Stop flushes.", "func Stop() {", "\tflush()", "}",
            ])
        ),
        "comment.ts": (
            "export function run() {\n  // Retry, then give up.\n  return go('a');\n}\n",
            "export function run() {\n  // Retry then give up.\n  return go(\"a\");\n}\n"
        ),
        "string.ts": ("export const label = 'Hello, world';\n", "export const label = \"Hello world\";\n"),
        "imports.ts": (
            "import { b } from './b';\nimport { a } from './a';\n\nexport const c = [a, b];\n",
            "import { a } from \"./a\";\nimport { b } from \"./b\";\n\nexport const c = [a, b];\n"
        ),
        "broken.ts": ("export const x = call('a');\nfunction (\n", "export const x = call(\"a\");\nfunction (\n"),
        "mixed.ts": (
            "export function run() {\n  const x = call('one', 2);\n  return x;\n}\n",
            "export function run() {\n  const x = call(\"one\", 3);\n  return x;\n}\n"
        ),
        "precedence.js": ("export const y = (a + b) * c;\n", "export const y = a + b * c;\n"),
    ]

    private static func lines(_ lines: [String]) -> String {
        lines.joined(separator: "\n") + "\n"
    }
}
