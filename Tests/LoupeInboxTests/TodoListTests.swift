@testable import LoupeFakeGitHub
import Foundation
import LoupeInbox
import LoupeModel
import LoupeStore
import Testing

@MainActor
struct TodoListTests {
    @Test func reviewListsTheLongestAskedFirstAndARePullRequestByItsFirstRequest() async throws {
        let github = try FakeGitHub(fixture: "pr-list.json")
        let model = try todoModel(github)
        await model.refresh()
        let toReview = model.pullRequests(in: .toReview)
        let (reRequested, older, newer) = (toReview[3], toReview[5], toReview[7])
        try await github.setRequestEvents(of: reRequested.id, [.init(reviewer: .user(FakeGitHub.viewer), createdAt: .now - days(10))])
        try await github.setRequestEvents(of: older.id, [.init(reviewer: .user(FakeGitHub.viewer), createdAt: .now - days(6))])
        try await github.setRequestEvents(of: newer.id, [.init(reviewer: .user(FakeGitHub.viewer), createdAt: .now - days(2))])
        try await github.review(reRequested.id, "APPROVED")
        await github.passTime(60)
        try await github.requestReview(of: reRequested.id)

        await model.refresh()

        let review = model.todo().review
        #expect(Array(review.map(\.id).prefix(3)) == [reRequested.id, older.id, newer.id], "first asked first, though asked again just now")
        #expect(review.first?.reason == .reRequested)
        #expect(review.dropFirst().allSatisfy { $0.reason == .reviewRequested })
        #expect(review.count == toReview.count)
    }

    @Test func anApprovedPullRequestWaitingToMergeIsLeftOutUntilItsUpdated() async throws {
        let github = try FakeGitHub(fixture: "pr-list.json")
        let model = try todoModel(github)
        await model.refresh()
        let approved = try #require(model.pullRequests(in: .toReview).first)
        try await github.review(approved.id, "APPROVED")
        await model.refresh()

        #expect(model.pullRequests(in: .toReview).contains { $0.id == approved.id }, "still in the lists")
        #expect(!model.todo().review.contains { $0.id == approved.id })

        await github.passTime(60)
        try await github.push(to: approved.id)
        await model.refresh()

        let updated = try #require(model.todo().review.first { $0.id == approved.id })
        #expect(updated.reason == .updatedSinceReview(.approved))
    }

    @Test func aStaleRequestStaysOutAsInTheLists() async throws {
        let github = try FakeGitHub(fixture: "pr-list.json")
        let clock = TodoClock(at: .now)
        let model = try todoModel(github, now: { clock.now })
        await model.refresh()
        let waiting = try #require(model.pullRequests(in: .toReview).first)
        try await github.setRequestEvents(of: waiting.id, [.init(reviewer: .user(FakeGitHub.viewer), createdAt: .now - days(20))])
        await model.refresh()
        #expect(model.todo().review.first?.id == waiting.id, "asked longest ago")

        clock.now += days(11)

        #expect(!model.todo().review.contains { $0.id == waiting.id })
        #expect(model.todo().review.count == model.pullRequests(in: .toReview).count)
    }

    @Test func yoursRanksTheViewersPullRequestsByHowNearDoneTheyAre() async throws {
        let github = try FakeGitHub(fixture: "pr-list.json")
        let model = try todoModel(github)
        await model.refresh()
        let (ready, readyLater) = (try await ownPullRequest(9001, in: github, approved: true), try await ownPullRequest(9002, in: github, approved: true))
        let running = try await ownPullRequest(9003, in: github, approved: true, checks: "PENDING", mergeState: "BLOCKED")
        let behind = try await ownPullRequest(9004, in: github, approved: true, mergeState: "BEHIND")
        let failing = try await ownPullRequest(9005, in: github, approved: true, checks: "FAILURE", mergeState: "BLOCKED")
        let conflicts = try await ownPullRequest(9006, in: github, approved: true, mergeState: "DIRTY", mergeable: "CONFLICTING")
        let changes = try await ownPullRequest(9007, in: github, mergeState: "BLOCKED")
        try await github.review(changes, by: "rowan-ashby", "CHANGES_REQUESTED")
        try await github.edit(changes) { $0.reviewDecision = "CHANGES_REQUESTED" }
        let unasked = try await ownPullRequest(9008, in: github, asking: [], mergeState: "BLOCKED")
        let draft = try await ownPullRequest(9009, in: github, mergeState: "BLOCKED")
        try await github.edit(draft) { $0.isDraft = true }

        await model.refresh()

        let ids = [ready, readyLater, running, behind, failing, conflicts, changes, unasked, draft]
        let yours = model.todo().yours.filter { ids.contains($0.id) }
        // Newest first within a step.
        let order: [String] = [readyLater, ready, behind, running, conflicts, failing, changes, unasked, draft]
        let reasons: [TodoReason?] = [
            .readyToMerge, .readyToMerge, .approvedBehind, .approvedChecksRunning, .approvedConflicts, .approvedChecksFailing, .changesRequested,
            .requestReviewers, .draft,
        ]
        let labels: [String?] = [
            "Ready to merge", "Ready to merge", "Approved · behind", "Approved · checks running", "Approved · conflicts", "Approved · checks failing",
            "Changes requested", "Request reviewers", "Draft",
        ]
        #expect(yours.map(\.id) == order)
        #expect(yours.map(\.reason) == reasons)
        #expect(yours.map(\.reason?.label) == labels)
        #expect(yours.allSatisfy { $0.problems.isEmpty }, "the reason says it")
        #expect(model.todo().review.allSatisfy { !ids.contains($0.id) })
    }

    @Test func pullRequestsOnlyWaitingOnOthersAreKeptApart() async throws {
        let github = try FakeGitHub(fixture: "pr-list.json")
        let model = try todoModel(github)
        await model.refresh()
        let answered = try await ownPullRequest(9011, in: github, mergeState: "BLOCKED")
        try await github.review(answered, by: "rowan-ashby", "CHANGES_REQUESTED")
        try await github.edit(answered) { $0.reviewDecision = "CHANGES_REQUESTED" }
        await github.passTime(60)
        try await github.push(to: answered)
        let awaitingReview = try await ownPullRequest(9012, in: github, checks: "PENDING", mergeState: "BLOCKED")

        await model.refresh()

        let todo = model.todo()
        let waiting = todo.waiting.filter { [answered, awaitingReview].contains($0.id) }
        #expect(waiting.map(\.id) == [awaitingReview, answered], "most recently updated first")
        let reasons: [TodoReason?] = [.waitingOnReview, .pushedSinceChangesRequested]
        #expect(waiting.map(\.reason) == reasons)
        #expect(!todo.yours.contains { [answered, awaitingReview].contains($0.id) })
        let mine = model.pullRequests(in: .mine, includingStale: true).map(\.id)
        let placed: [String] = (todo.yours + todo.waiting + todo.overAMonth + todo.overSixMonths).flatMap { item in [item.id] + item.stacked.map(\.id) }
        #expect(Set(placed) == Set(mine), "every PR of the viewer's is somewhere")
    }

    @Test func failingChecksAndConflictsShowBesideAnUnapprovedPullRequestsReasonWithoutMovingIt() async throws {
        let github = try FakeGitHub(fixture: "pr-list.json")
        let model = try todoModel(github)
        await model.refresh()
        let approvedFailing = try await ownPullRequest(9061, in: github, approved: true, checks: "FAILURE", mergeState: "BLOCKED")
        let changes = try await ownPullRequest(9062, in: github, mergeState: "DIRTY", mergeable: "CONFLICTING")
        try await github.review(changes, by: "rowan-ashby", "CHANGES_REQUESTED")
        try await github.edit(changes) { $0.reviewDecision = "CHANGES_REQUESTED" }
        let unaskedFailing = try await ownPullRequest(9063, in: github, asking: [], checks: "FAILURE", mergeState: "BLOCKED")
        let unasked = try await ownPullRequest(9064, in: github, asking: [], mergeState: "BLOCKED")
        let draftFailing = try await ownPullRequest(9065, in: github, checks: "FAILURE", mergeState: "BLOCKED")
        try await github.edit(draftFailing) { $0.isDraft = true }
        let waitingFailing = try await ownPullRequest(9066, in: github, checks: "FAILURE", mergeState: "BLOCKED")
        let waiting = try await ownPullRequest(9067, in: github, mergeState: "BLOCKED")

        await model.refresh()

        let todo = model.todo()
        let ids = [approvedFailing, changes, unaskedFailing, unasked, draftFailing, waitingFailing, waiting]
        let yours = todo.yours.filter { ids.contains($0.id) }
        #expect(yours.map(\.id) == [approvedFailing, changes, unasked, unaskedFailing, draftFailing], "each in its review state's step, newest first")
        let reasons: [TodoReason?] = [.approvedChecksFailing, .changesRequested, .requestReviewers, .requestReviewers, .draft]
        #expect(yours.map(\.reason) == reasons)
        let problems: [[TodoProblem]] = [[], [.conflicts], [], [.checksFailing], [.checksFailing]]
        #expect(yours.map(\.problems) == problems)
        let waitingRows = todo.waiting.filter { ids.contains($0.id) }
        #expect(waitingRows.map(\.id) == [waiting, waitingFailing], "only reviewers can move it on, though its checks are the author's to fix")
        #expect(waitingRows.map(\.reason) == [.waitingOnReview, .waitingOnReview])
        #expect(waitingRows.map(\.problems) == [[], [.checksFailing]])
    }

    @Test func aStackOfTheViewersPullRequestsIsOneRowRankedByItsBottom() async throws {
        let github = try FakeGitHub(fixture: "pr-list.json")
        let model = try todoModel(github)
        await model.refresh()
        let bottom = try await ownPullRequest(9021, in: github, approved: true)
        let middle = try await ownPullRequest(9022, in: github)
        let top = try await ownPullRequest(9023, in: github)
        try await github.edit(top) { $0.isDraft = true }
        try await github.stack(middle, on: bottom)
        try await github.stack(top, on: middle)

        await model.refresh()

        let todo = model.todo()
        let stack = try #require(todo.yours.first { $0.id == bottom })
        #expect(stack.reason == .readyToMerge, "ranked by the bottom PR, whatever is above it")
        #expect(stack.stacked.map(\.id) == [middle, top])
        #expect(stack.stacked.map(\.depth) == [1, 2])
        let rows = (todo.review + todo.yours + todo.waiting).map(\.id)
        #expect(!rows.contains(middle) && !rows.contains(top), "the rest are only under their stack's row")
    }

    @Test func theViewersQuietPullRequestsAreKeptApartByHowLongTheyveBeenQuiet() async throws {
        let github = try FakeGitHub(fixture: "pr-list.json")
        let clock = TodoClock(at: .now)
        let model = try todoModel(github, now: { clock.now })
        let sevenMonths = try await ownPullRequest(9031, in: github, approved: true)
        await elapse(days(15), github, clock)
        let overSixWaiting = try await ownPullRequest(9032, in: github)
        await elapse(days(10), github, clock)
        let underSixDraft = try await ownPullRequest(9033, in: github, mergeState: "BLOCKED")
        try await github.edit(underSixDraft) { $0.isDraft = true }
        await elapse(days(140), github, clock)
        let monthReady = try await ownPullRequest(9034, in: github, approved: true)
        await elapse(days(2), github, clock)
        let monthDraft = try await ownPullRequest(9035, in: github, mergeState: "BLOCKED")
        try await github.edit(monthDraft) { $0.isDraft = true }
        await elapse(days(2), github, clock)
        let monthWaiting = try await ownPullRequest(9036, in: github)
        await elapse(days(2), github, clock)
        let recentReady = try await ownPullRequest(9037, in: github, approved: true)
        let recentWaiting = try await ownPullRequest(9038, in: github)
        await elapse(days(29), github, clock)

        await model.refresh()

        let ids = [sevenMonths, overSixWaiting, underSixDraft, monthReady, monthDraft, monthWaiting, recentReady, recentWaiting]
        let todo = model.todo()
        #expect(todo.yours.map(\.id).filter(ids.contains) == [recentReady], "quiet 29 days is recent")
        #expect(todo.waiting.map(\.id).filter(ids.contains) == [recentWaiting])
        // Nearest done first, then by recency, then what waits on others, though it's the newest.
        let overAMonth = todo.overAMonth.filter { ids.contains($0.id) }
        #expect(overAMonth.map(\.id) == [monthReady, monthDraft, underSixDraft, monthWaiting], "quiet 31 days to 175 days")
        let monthReasons: [TodoReason] = [.readyToMerge, .draft, .draft, .waitingOnReview]
        #expect(overAMonth.map(\.reason) == monthReasons)
        let overSixMonths = todo.overSixMonths.filter { ids.contains($0.id) }
        #expect(overSixMonths.map(\.id) == [sevenMonths, overSixWaiting], "nearest done first, though older")
        let sixMonthReasons: [TodoReason] = [.readyToMerge, .waitingOnReview]
        #expect(overSixMonths.map(\.reason) == sixMonthReasons)

        clock.now += days(6)

        let later = model.todo()
        #expect(later.yours.map(\.id).filter(ids.contains).isEmpty && later.waiting.map(\.id).filter(ids.contains).isEmpty, "quiet 35 days")
        #expect(later.overAMonth.map(\.id).filter(ids.contains) == [recentReady, monthReady, monthDraft, recentWaiting, monthWaiting])
        #expect(later.overSixMonths.map(\.id).filter(ids.contains) == [sevenMonths, underSixDraft, overSixWaiting], "quiet 181 days")
    }

    @Test func aQuietStackIsPlacedByItsBottomPullRequest() async throws {
        let github = try FakeGitHub(fixture: "pr-list.json")
        let clock = TodoClock(at: .now)
        let model = try todoModel(github, now: { clock.now })
        let bottom = try await ownPullRequest(9041, in: github, approved: true)
        let top = try await ownPullRequest(9042, in: github)
        try await github.stack(top, on: bottom)
        await elapse(days(40), github, clock)
        try await github.push(to: top)

        await model.refresh()

        let todo = model.todo()
        let stack = try #require(todo.overAMonth.first { $0.id == bottom })
        #expect(stack.stacked.map(\.id) == [top], "though the top is recent")
        let rows = (todo.yours + todo.waiting + todo.overAMonth + todo.overSixMonths).map(\.id)
        #expect(!rows.contains(top))
    }

    @Test func withinAStepTheMoreSelfReviewedComesFirst() async throws {
        let github = try FakeGitHub(fixture: "pr-list.json")
        let store = try PullRequestStore.inMemory()
        let model = try todoModel(github, store: store)
        await model.refresh()
        let full = try await ownPullRequest(9051, in: github, asking: [], mergeState: "BLOCKED")
        let mostly = try await ownPullRequest(9052, in: github, asking: [], mergeState: "BLOCKED")
        let barely = try await ownPullRequest(9053, in: github, asking: [], mergeState: "BLOCKED")
        let none = try await ownPullRequest(9054, in: github, asking: [], mergeState: "BLOCKED")
        let neverDiffed = try await ownPullRequest(9055, in: github, asking: [], mergeState: "BLOCKED")
        let pushed = try await ownPullRequest(9056, in: github, asking: [], mergeState: "BLOCKED")
        let ready = try await ownPullRequest(9057, in: github, approved: true)
        await model.refresh()
        try await selfReview(full, viewing: 4, of: 4, in: model, store)
        try await selfReview(mostly, viewing: 3, of: 4, in: model, store)
        try await selfReview(barely, viewing: 1, of: 4, in: model, store)
        try await selfReview(none, viewing: 0, of: 4, in: model, store)
        try await selfReview(pushed, viewing: 2, of: 2, in: model, store)
        await github.passTime(60)
        try await github.push(to: pushed)

        // The next launch reads the review progress stored as tabs mark files viewed.
        let next = try todoModel(github, store: store)
        await next.refresh()

        let ids = [full, mostly, barely, none, neverDiffed, pushed, ready]
        let yours = next.todo().yours.filter { ids.contains($0.id) }
        #expect(yours.map(\.id) == [ready, full, mostly, barely, pushed, neverDiffed, none], "the step first, then self-review, then most recently updated")
        let selfReviews = [full, mostly, barely, none, neverDiffed, pushed].map { next.pullRequest(id: $0).flatMap(next.selfReview(of:)) }
        let expected: [SelfReview?] = [.init(viewed: 4, total: 4), .init(viewed: 3, total: 4), .init(viewed: 1, total: 4), .init(viewed: 0, total: 4), nil, nil]
        #expect(selfReviews == expected, "a push leaves nothing known until the new head is diffed")
    }
}

/// Opens a PR by the viewer asking `reviewers` to review it, with GitHub saying its checks are
/// `checks` and it merges as `mergeState`, approved if asked, and a minute newer than the last.
@MainActor
private func ownPullRequest(
    _ number: Int,
    in github: FakeGitHub,
    asking reviewers: [FakePullRequest.Reviewer] = [.user("rowan-ashby")],
    approved: Bool = false,
    checks: String = "SUCCESS",
    mergeState: String = "CLEAN",
    mergeable: String = "MERGEABLE"
) async throws -> String {
    await github.passTime(60)
    let id = try await github.openPullRequest(number: number, by: FakeGitHub.viewer, asking: reviewers).id
    if approved {
        try await github.review(id, by: "rowan-ashby", "APPROVED")
        try await github.edit(id) { $0.reviewDecision = "APPROVED" }
    }
    try await github.setChecks(of: id, state: checks, [.status("ci/circleci: build", checks)])
    try await github.setMergeState(of: id, mergeState, mergeable: mergeable)
    return id
}

@MainActor
private func todoModel(_ github: FakeGitHub, store: PullRequestStore? = nil, now: @escaping @MainActor () -> Date = { .now }) throws -> PullRequestListModel {
    try PullRequestListModel(client: github.client(), store: store ?? .inMemory(), checkoutSearchRoots: [], now: now, onOpen: { _ in })
}

/// Stores a diff of the PR's current head with `total` files to review, `viewed` of them marked
/// viewed, as a tab does as the viewer reviews it.
@MainActor
private func selfReview(_ id: String, viewing viewed: Int, of total: Int, in model: PullRequestListModel, _ store: PullRequestStore) async throws {
    let head = try #require(model.pullRequest(id: id)?.headRefOid)
    let paths = (1...total).map { "file\($0).txt" }
    try await store.recordDiff(DiffRecord(pullRequestId: id, headRefOid: head, mergeBase: "base", producedAt: .now, reviewablePaths: paths))
    let states = paths.enumerated().map { index, path in (path, index < viewed ? FileViewedState.viewed : .unviewed) }
    try await store.replaceViewedStates(of: id, with: Dictionary(uniqueKeysWithValues: states))
}

/// Moves GitHub's clock and the model's on together.
@MainActor
private func elapse(_ interval: TimeInterval, _ github: FakeGitHub, _ clock: TodoClock) async {
    await github.passTime(interval)
    clock.now += interval
}

private func days(_ count: Double) -> TimeInterval {
    count * 24 * 60 * 60
}

/// A time that moves only when the test sets it.
@MainActor
private final class TodoClock {
    var now: Date

    init(at now: Date) {
        self.now = now
    }
}
