@testable import LoupeFakeGitHub
import Foundation
import LoupeCore
import LoupeGit
import LoupeInbox
import LoupeModel
import LoupeStore
import Testing

@MainActor
struct ContextExpansionTests {
    @Test func revealingEveryHiddenLineGivesWhatGitShowsWithTheWholeFileAsContext() async throws {
        let app = try await ExpansionApp()
        let repo = try await FakeRepository()
        let pullRequest = try await app.pushPullRequest(in: repo)
        let tab = try await app.open(pullRequest)
        let diff = try #require(tab.file("app.go"))
        #expect(diff.hunks.count == 2)

        // Its end is offered once the file has been read.
        #expect(tab.expandableContext(of: diff) == ExpandableContext())
        await tab.readContext(of: diff)
        #expect(tab.expandableContext(of: diff) == ExpandableContext(newLineCount: 61))

        await tab.expandContext(of: diff, ContextExpansion(hunk: 1, direction: .above))
        #expect(tab.expandedFile(diff).hunks.count == 2)
        await tab.expandContext(of: diff, ContextExpansion(hunk: 0, direction: .below))
        #expect(tab.expandedFile(diff).hunks.count == 1, "the last of the gap closes it")
        await tab.expandContext(of: diff, ContextExpansion(hunk: 0, direction: .above))
        await tab.expandContext(of: diff, ContextExpansion(hunk: 0, direction: .below, lines: nil))

        let whole = try await repo.git(["diff", "-U1000", pullRequest.baseRefOid ?? "", pullRequest.headRefOid ?? "", "--", "app.go"], in: repo.checkout)
        let expected = try #require(Diff(parsing: whole + "\n").files.first)
        let shown = tab.expandedFile(diff)
        #expect(shown.hunks.map(\.header) == expected.hunks.map(\.header))
        #expect(shown.hunks.map(\.lines) == expected.hunks.map(\.lines))
    }

    @Test func whatsRevealedIsKeptPerFileAndRangeUntilTheDiffIsProducedAgain() async throws {
        let app = try await ExpansionApp()
        let repo = try await FakeRepository()
        let pullRequest = try await app.pushPullRequest(in: repo)
        let tab = try await app.open(pullRequest)
        let diff = try #require(tab.file("app.go"))
        let added = try #require(tab.file("new.go"))
        #expect(tab.expandableContext(of: added) == nil, "an added file is shown whole")

        await tab.expandContext(of: diff, ContextExpansion(hunk: 0, direction: .above))
        #expect(tab.expandedFile(diff).hunks[0].newStart == 1)

        tab.selectedFile = added.id
        tab.selectedFile = diff.id
        #expect(tab.expandedFile(diff).hunks[0].newStart == 1, "kept while looking at another file")

        // A commit's own changes are a different range, so nothing is revealed there yet.
        let commit = try #require(tab.ready?.commits.first)
        await tab.show(.commit(commit.oid))
        let inCommit = try #require(tab.file("app.go"))
        #expect(tab.expandedFile(inCommit).hunks[0].newStart == 7)
        await tab.show(.all)
        #expect(tab.expandedFile(diff).hunks[0].newStart == 1)

        await tab.reload()
        #expect(tab.expandedFile(try #require(tab.file("app.go"))).hunks[0].newStart == 7)
    }

    @Test func collapsingHidesEverythingRevealedInTheFileForTheChangesShown() async throws {
        let app = try await ExpansionApp()
        let repo = try await FakeRepository()
        let pullRequest = try await app.pushPullRequest(in: repo)
        let tab = try await app.open(pullRequest)
        let diff = try #require(tab.file("app.go"))
        #expect(!tab.hasRevealedContext(of: diff))

        await tab.expandContext(of: diff, ContextExpansion(hunk: 0, direction: .above))
        await tab.expandContext(of: diff, ContextExpansion(hunk: 1, direction: .above))
        #expect(tab.hasRevealedContext(of: diff))

        // What's revealed in a commit's own changes is its own, so it stays.
        let commit = try #require(tab.ready?.commits.first)
        await tab.show(.commit(commit.oid))
        let inCommit = try #require(tab.file("app.go"))
        await tab.expandContext(of: inCommit, ContextExpansion(hunk: 0, direction: .above))
        await tab.show(.all)

        tab.collapseContext(of: diff)
        #expect(!tab.hasRevealedContext(of: diff))
        let shown = tab.expandedFile(diff)
        #expect(shown.hunks.map(\.header) == diff.hunks.map(\.header), "back to the diff as produced")
        #expect(shown.hunks.map(\.lines) == diff.hunks.map(\.lines))

        await tab.show(.commit(commit.oid))
        #expect(tab.hasRevealedContext(of: inCommit))
        #expect(tab.expandedFile(inCommit).hunks[0].newStart == 1)
    }

    @Test func eachHunkSaysWhichFunctionItsInAndCanShowAllOfIt() async throws {
        let app = try await ExpansionApp()
        let repo = try await FakeRepository()
        let pullRequest = try await app.pushPullRequest(in: repo, changing: "server.go", from: server, to: server.replacingOccurrences(of: "w.Write(s.name)", with: "w.Write([]byte(s.name))"))
        let tab = try await app.open(pullRequest)
        let diff = try #require(tab.file("server.go"))
        #expect(tab.hunkScopes(of: diff).isEmpty, "known once the file is read")

        await tab.readContext(of: diff)
        let scope = try #require(tab.hunkScopes(of: diff).first ?? nil)
        #expect(scope.crumbs == ["func (s *Server) Handle"])
        #expect(scope.noun == "function")
        #expect(scope.reveal == 8...19)

        await tab.revealScope(of: diff, lines: 8...19)
        let shown = tab.expandedFile(diff)
        #expect(shown.hunks.map(\.newLines) == [8..<20], "the method from its signature to its closing brace")
        #expect(shown.hunks[0].lines.first?.text == "func (s *Server) Handle(w Writer, r *Request) {")
        #expect(tab.hunkScopes(of: diff).map { $0?.reveal } == [nil], "nothing more to show")
        #expect(tab.hunkScopes(of: diff).first??.crumbs == ["func (s *Server) Handle"])

        // Hiding what's revealed offers it again.
        tab.collapseContext(of: diff)
        #expect(tab.hunkScopes(of: diff).first??.reveal == 8...19)
    }

    @Test func aHunkThatOnlyRemovesLinesIsPlacedByTheFileItRemovesThemFrom() async throws {
        let app = try await ExpansionApp()
        let repo = try await FakeRepository()
        let pullRequest = try await app.pushPullRequest(in: repo, changing: "server.go", from: server, to: server.replacingOccurrences(of: "\tprintln(text)\n", with: ""))
        let tab = try await app.open(pullRequest)
        let diff = try #require(tab.file("server.go"))
        #expect(diff.hunks.allSatisfy { !$0.lines.contains(where: \.isAddition) })

        await tab.readContext(of: diff)
        // The new file's `log` is just the lines around where the removed one was, so only the
        // base's says the removal was inside it.
        let scope = try #require(tab.hunkScopes(of: diff).first ?? nil)
        #expect(scope.crumbs == ["func (s *Server) log"])
        #expect(scope.reveal == nil, "all of it shows already")
    }
}

/// A Go server whose `Handle` is long enough to be partly hidden around a change in its middle.
private let server = """
    package server

    type Server struct {
    \tname  string
    \tcount int
    }

    func (s *Server) Handle(w Writer, r *Request) {
    \tif r == nil {
    \t\treturn
    \t}
    \ts.count++
    \ts.log("handling")
    \tw.Write(s.name)
    \ts.log("handled")
    \ts.flush()
    \ts.done++
    \ts.close()
    }

    func (s *Server) log(text string) {
    \tprintln(text)
    }

    """

/// The app's models over the PR fixture and an in-memory store.
@MainActor
private struct ExpansionApp {
    let github: FakeGitHub
    let details = FakePullRequestDetails()
    let store: PullRequestStore
    let tabs: TabsModel

    init() async throws {
        github = try FakeGitHub(fixture: "pr-list.json")
        store = try PullRequestStore.inMemory()
        let lists = PullRequestListModel(client: github.client(), store: store, checkoutSearchRoots: [], onOpen: { _ in })
        tabs = TabsModel.manuallyTimed(lists: lists, store: store, client: details.client(), notifications: github.notifications())
        await tabs.lists.refresh()
    }

    /// Makes the first to-review PR change a 60-line `app.go` in two places far apart, three
    /// lines for one near the top and one line removed near the end, then add `new.go`.
    func pushPullRequest(in repo: FakeRepository) async throws -> PullRequestSummary {
        let listed = try #require(tabs.lists.pullRequests(in: .toReview).first)
        try await store.updateLocalRepos(saving: [LocalRepo(nameWithOwner: listed.repository, path: repo.checkout, verifiedAt: .now)])
        let lines = (1...60).map { "\($0) line" }
        let branchPoint = try await repo.commit(["app.go": lines.joined(separator: "\n") + "\n"], message: "Start")
        try await repo.push()
        try await repo.switchTo("feature", creatingFrom: "main")
        var changed = lines
        changed.remove(at: 49)
        changed.replaceSubrange(9...9, with: ["10a", "10b", "10c"])
        try await repo.commit(["app.go": changed.joined(separator: "\n") + "\n"], message: "Change app.go")
        let head = try await repo.commit(["new.go": "package app\n"], message: "Add new.go")
        try await repo.push(asPullRequest: listed.number)
        try await github.edit(listed.id) { $0.headRefOid = head; $0.baseRefOid = branchPoint }
        await tabs.lists.refresh()
        return try #require(tabs.lists.pullRequest(id: listed.id))
    }

    /// Makes the first to-review PR change `path` from `old` to `new`.
    func pushPullRequest(in repo: FakeRepository, changing path: String, from old: String, to new: String) async throws -> PullRequestSummary {
        let listed = try #require(tabs.lists.pullRequests(in: .toReview).first)
        try await store.updateLocalRepos(saving: [LocalRepo(nameWithOwner: listed.repository, path: repo.checkout, verifiedAt: .now)])
        let branchPoint = try await repo.commit([path: old], message: "Start")
        try await repo.push()
        try await repo.switchTo("feature", creatingFrom: "main")
        let head = try await repo.commit([path: new], message: "Change \(path)")
        try await repo.push(asPullRequest: listed.number)
        try await github.edit(listed.id) { $0.headRefOid = head; $0.baseRefOid = branchPoint }
        await tabs.lists.refresh()
        return try #require(tabs.lists.pullRequest(id: listed.id))
    }

    func open(_ pullRequest: PullRequestSummary) async throws -> PullRequestTab {
        tabs.open(pullRequest)
        let tab = try #require(tabs.tab(id: pullRequest.id))
        await tab.load()
        return tab
    }
}
