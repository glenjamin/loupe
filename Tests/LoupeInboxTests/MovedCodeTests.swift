@testable import LoupeFakeGitHub
import Foundation
import LoupeCore
import LoupeInbox
import LoupeModel
import LoupeStore
import Testing

@MainActor
struct MovedCodeTests {
    @Test func aPRsMovedFunctionIsNotedAtBothEndsAndItsNoteLeadsToTheOtherFile() async throws {
        let (app, pullRequest) = try await MovedCodeApp.pushPullRequest()
        let tab = try await app.open(pullRequest)

        #expect(tab.moves(in: "summary.go").map(\.note) == ["Moved from report.go:5"])
        #expect(tab.moves(in: "report.go").map(\.note) == ["Moved to summary.go:3"])

        let left = try #require(tab.moves(in: "summary.go").first)
        tab.showMove(to: left.target)
        #expect(tab.selectedFile == "report.go")
        #expect(tab.revealingLine == DiffAnchor(path: "report.go", side: .left, line: 5))
    }

    @Test func hidingWhitespaceFindsTheMovesInThatDiffToo() async throws {
        let (app, pullRequest) = try await MovedCodeApp.pushPullRequest()
        let tab = try await app.open(pullRequest)
        await tab.setHidesWhitespace(true)
        #expect(tab.shownIgnoresWhitespace)
        #expect(tab.moves(in: "summary.go").map(\.note) == ["Moved from report.go:5"])
    }
}

/// A PR moving `summarize` out of `report.go` into a new `summary.go`.
@MainActor
private enum MovedCodeApp {
    static func pushPullRequest() async throws -> (ThreadsApp, PullRequestSummary) {
        let app = try await ThreadsApp()
        let repo = app.repo
        let listed = try #require(app.tabs.lists.pullRequests(in: .toReview).first)
        try await app.conversations.add(listed.id, number: listed.number)
        try await app.store.updateLocalRepos(saving: [LocalRepo(nameWithOwner: listed.repository, path: repo.checkout, verifiedAt: .now)])
        let summarize = """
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
        let print = "func Print(s Summary) {\n\tfmt.Println(s.Rows, s.Total)\n}\n"
        let branchPoint = try await repo.commit(["report.go": "package report\n\nimport \"fmt\"\n\n" + summarize + "\n" + print], message: "Start")
        try await repo.push()
        try await repo.switchTo("feature", creatingFrom: "main")
        let head = try await repo.commit([
            "report.go": "package report\n\nimport \"fmt\"\n\n" + print,
            "summary.go": "package report\n\n" + summarize,
        ], message: "Move summarize to its own file")
        try await repo.push(asPullRequest: listed.number)
        try await app.github.edit(listed.id) { $0.headRefOid = head; $0.baseRefOid = branchPoint }
        await app.conversations.setHead(head, of: listed.id)
        await app.tabs.lists.refresh()
        return (app, try #require(app.tabs.lists.pullRequest(id: listed.id)))
    }
}
