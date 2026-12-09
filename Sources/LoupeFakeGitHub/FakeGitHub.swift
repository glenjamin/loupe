import Foundation
import LoupeGitHub
import LoupeModel

/// An in-memory api.github.com holding the viewer's PRs, the PRs awaiting their review, and a
/// merged PR in neither list from `probe/pr-by-number.json`. Like GitHub's GraphQL API it
/// rejects requests without the expected token, caps page sizes, pages with cursors, matches
/// searches by author, review request, the viewer's reviews, state and update time, looks up
/// nodes by id and PRs by repo and number with who their review is asked of and each
/// reviewer's latest verdict, serves each PR's checks and mergeability
/// as captured in `probe/pr-status.json`, answering a 502 as GitHub does when a lookup of
/// statuses asks for more checks than it works out within its time limit,
/// and bumps a PR's update time when it changes, though not when its checks do. Like its REST notifications, a
/// change to a PR notifies the viewer, who participates in every PR here, and a poll with
/// `If-Modified-Since` no older than the newest notification gets a 304. Tests can change PRs,
/// push commits to them or force-push them,
/// set the poll interval, refuse notifications, or make every GraphQL request fail.
actor FakeGitHub: HTTPTransport {
    enum Failure {
        case status(Int)
        case body(Data)

        static func fixture(_ name: String) throws -> Failure {
            .body(try Data(contentsOf: projectRoot.appending(path: "probe/\(name)")))
        }
    }

    static let validToken = "test-token"
    /// The account the probe was captured as.
    static let viewer = "glenjamin"

    /// In the order search returns them.
    private var pullRequests: [FakePullRequest]
    /// The merged PR in neither list, which new PRs are made from.
    private let unlistedPullRequest: FakePullRequest
    private let viewerTeams: Set<String>
    private let maxPageSize: Int
    private var failure: Failure?
    private(set) var requestCount = 0
    /// Every search string received, in order.
    private(set) var searches: [String] = []
    /// The ids of every lookup of PR rows by id, in order.
    private(set) var pullRequestLookups: [[String]] = []
    /// The ids of every lookup of PRs' stack neighbours, in order.
    private(set) var stackLookups: [[String]] = []
    /// The ids of every lookup of PRs' statuses, in order, answered or not.
    private(set) var statusLookups: [[String]] = []
    /// How many check contexts GitHub works out in one status lookup before its time limit;
    /// fifty recently active PRs of a few checks each run past it.
    static let statusLookupBudget = 200
    /// PRs whose status alone takes GitHub past its time limit, as when it's slow to work out
    /// their mergeability.
    private var slowStatuses: Set<String> = []
    /// Every lookup of a PR by repo and number, as `owner/name#number`, in order.
    private(set) var numberLookups: [String] = []
    /// The URLs of every lookup of linked PRs' titles and states, in order.
    private(set) var titleLookups: [[String]] = []
    /// When each PR's notification was last updated, by PR id.
    private var notified: [String: Date] = [:]
    /// What `X-Poll-Interval` says, or nil to leave it out.
    private var pollInterval: Int? = 60
    /// The input of every `mergePullRequest` received, in order.
    private(set) var mergesReceived: [MergeInput] = []
    /// Every change of a PR's base received, in order.
    private(set) var baseChangesReceived: [BaseChange] = []
    /// The PR id of every `markPullRequestReadyForReview` received, in order.
    private(set) var readyForReviewReceived: [String] = []
    /// Every asynchronous merge asked for through REST, in order.
    private(set) var asyncMergesReceived: [AsyncMergeInput] = []
    /// The uuid of every ask after a background merge, in order.
    private(set) var asyncMergePolls: [String] = []
    /// How many times a background merge is still running when asked after, before it's done.
    private var asyncMergeRuns = 1
    /// The background merges asked for, by uuid.
    private var backgroundMerges: [String: BackgroundMerge] = [:]
    /// The status notifications are refused with, as for a token without access to them.
    private var notificationsRefusal: Int?
    /// The status of each notifications poll, in order.
    private(set) var notificationPolls: [Int] = []
    /// The kinds of read a test can hold unanswered, as over a slow network.
    enum Gate: Hashable {
        /// `lookup` is by id; `numberLookup` by repo and number, as for a link.
        case search, lookup, numberLookup
    }
    private var held: Set<Gate> = []
    /// The requests waiting at the gate, by kind.
    private var waiting: [Gate: [CheckedContinuation<Void, Never>]] = [:]
    /// How far GitHub's clock is ahead of the real one, so a test can make changes later on.
    private var timePassed: TimeInterval = 0

    /// Serves the PRs captured in a probe response, with review requested of the viewer on
    /// the to-review ones just now. The probe asked GitHub to sort by update time; `reversed`
    /// checks the app doesn't depend on that.
    init(fixture: String, reversed: Bool = false, maxPageSize: Int = 100, viewerTeams: Set<String> = []) throws {
        let data = try Data(contentsOf: projectRoot.appending(path: "probe/\(fixture)"))
        let probe = try JSONDecoder().decode(ProbeResponse.self, from: data).data
        var toReview = probe.toReview.nodes
        for index in toReview.indices {
            toReview[index].requestedReviewers = [.user(Self.viewer)]
            toReview[index].requestEvents = [.init(reviewer: .user(Self.viewer), createdAt: .now)]
        }
        var all = probe.mine.nodes + toReview
        let statuses = try JSONDecoder().decode(StatusProbe.self, from: Data(contentsOf: projectRoot.appending(path: "probe/pr-status.json"))).data.nodes
        for index in all.indices {
            let status = statuses.first { $0?.id == all[index].id } ?? nil
            all[index].checkContexts = status?.commits.nodes.first?.commit.statusCheckRollup?.contexts.nodes ?? []
            all[index].mergeable = status?.mergeable ?? "UNKNOWN"
            all[index].mergeStateStatus = status?.mergeStateStatus ?? "UNKNOWN"
        }
        pullRequests = reversed ? all.reversed() : all
        let unlisted = try Data(contentsOf: projectRoot.appending(path: "probe/pr-by-number.json"))
        unlistedPullRequest = try JSONDecoder().decode(NumberProbe.self, from: unlisted).data.repository.pullRequest
        pullRequests.append(unlistedPullRequest)
        self.viewerTeams = viewerTeams
        self.maxPageSize = maxPageSize
    }

    nonisolated func client(token: String = validToken) -> GitHubClient {
        client { token }
    }

    nonisolated func client(token: @escaping GitHubClient.TokenProvider) -> GitHubClient {
        GitHubClient(token: token, transport: self)
    }

    nonisolated func notifications() -> GitHubNotifications {
        GitHubNotifications(token: { Self.validToken }, transport: self)
    }

    /// The open PRs a full load of `list` finds.
    func pullRequests(in list: PullRequestList) -> [FakePullRequest] {
        let searched: [SearchQuery.Who] = switch list {
        case .mine: [.author]
        case .toReview: [.reviewRequested, .reviewedBy]
        }
        return pullRequests.filter { pullRequest in pullRequest.state == "OPEN" && searched.contains { matches(pullRequest, $0) } }
    }

    /// Changes the PR with `id`, which GitHub records as an update.
    func edit(_ id: String, _ change: @Sendable (inout FakePullRequest) throws -> Void) throws {
        let index = try require(pullRequests.firstIndex { $0.id == id })
        let previous = updatedAt(pullRequests[index])
        try change(&pullRequests[index])
        // A head set directly is a commit pushed on top, unless the PR already had it.
        let head = pullRequests[index].headRefOid
        if !pullRequests[index].history.contains(where: { $0.oid == head }) {
            pullRequests[index].history.append(.init(oid: head, committedDate: .now + timePassed))
        }
        // A second on from the last at least, as the update time is in whole seconds and a test's
        // changes come quicker than a person's.
        pullRequests[index].updatedAt = max(.now + timePassed, previous + 1).formatted(.iso8601)
        // A second on from the last at least, so each change reaches a poll that saw the last;
        // HTTP dates are whole seconds.
        notified[id] = max(.now, (notified.values.max() ?? Self.quietSince) + 1)
    }

    /// Opens PR `number` by `author` in `repository`, or the unlisted PR's repo, asking
    /// `reviewers` to review it, as just made: in neither of the viewer's lists until their
    /// searches next ask. Its branch is its own, onto master.
    @discardableResult
    func openPullRequest(number: Int, by author: String, asking reviewers: [FakePullRequest.Reviewer] = [], in repository: String? = nil) throws -> FakePullRequest {
        var pullRequest = unlistedPullRequest
        if let repository { pullRequest.repository = .init(nameWithOwner: repository) }
        pullRequest.id = "PR_new_\(number)"
        pullRequest.number = number
        pullRequest.url = "https://github.com/\(pullRequest.repository.nameWithOwner)/pull/\(number)"
        pullRequest.title = "New PR \(number)"
        pullRequest.author = .init(login: author)
        pullRequest.state = "OPEN"
        pullRequest.mergedAt = nil
        pullRequest.closedAt = nil
        pullRequest.reviewDecision = "REVIEW_REQUIRED"
        pullRequest.requestedReviewers = []
        pullRequest.requestEvents = []
        pullRequest.reviews = []
        pullRequest.headRefName = "branch-\(number)"
        pullRequest.baseRefName = "master"
        pullRequest.stackId = nil
        pullRequest.stackPosition = nil
        pullRequests.append(pullRequest)
        try edit(pullRequest.id) { _ in }
        for reviewer in reviewers {
            try requestReview(of: pullRequest.id, from: reviewer)
        }
        return try require(pullRequests.first { $0.id == pullRequest.id })
    }

    /// Asks `reviewer` to review the PR with `id` at `date`, or now, as a request or re-request,
    /// which GitHub records as an update.
    func requestReview(of id: String, from reviewer: FakePullRequest.Reviewer = .user(viewer), at date: Date? = nil) throws {
        let date = date ?? .now + timePassed
        try edit(id) { pullRequest in
            pullRequest.requestEvents.append(.init(reviewer: reviewer, createdAt: date))
            if !pullRequest.requestedReviewers.contains(reviewer) { pullRequest.requestedReviewers.append(reviewer) }
        }
    }

    /// Submits a review of the PR with `id` by `login`, as GitHub does: any review, a comment
    /// included, answers their request for review. It's on `commit`, or the PR's head.
    func review(_ id: String, by login: String = viewer, _ state: String, commit: String? = nil) throws {
        let submittedAt = Date.now + timePassed
        try edit(id) { pullRequest in
            pullRequest.reviews.append(.init(login: login, state: state, submittedAt: submittedAt, commit: commit ?? pullRequest.headRefOid))
            pullRequest.requestedReviewers.removeAll { $0 == .user(login) }
        }
    }

    /// Pushes `count` new commits on top of the PR's head, returning the new head.
    @discardableResult
    func push(to id: String, commits count: Int = 1) throws -> String {
        let pushedAt = Date.now + timePassed
        let start = try require(pullRequests.first { $0.id == id }).history.count
        let pushed = (start..<start + count).map { fakeOid("\(id) commit \($0)") }
        let head = try require(pushed.last)
        try edit(id) { pullRequest in
            pullRequest.history += pushed.map { .init(oid: $0, committedDate: pushedAt) }
            pullRequest.headRefOid = head
            pullRequest.commitCount.totalCount += count
        }
        return head
    }

    /// Force-pushes a single new commit as the PR's branch, replacing what was there.
    func forcePush(_ id: String) throws {
        let pushedAt = Date.now + timePassed
        try edit(id) { pullRequest in
            let head = fakeOid("\(id) rewritten \(pullRequest.forcePushes.count)")
            pullRequest.history = [.init(oid: head, committedDate: pushedAt)]
            pullRequest.forcePushes.append(pushedAt)
            pullRequest.headRefOid = head
            pullRequest.commitCount.totalCount = 1
        }
    }

    /// Dismisses `login`'s latest approval or request for changes on the PR with `id`.
    func dismissReview(of id: String, by login: String = viewer) throws {
        try edit(id) { pullRequest in
            let index = try require(pullRequest.reviews.lastIndex { $0.login == login && ["APPROVED", "CHANGES_REQUESTED"].contains($0.state) })
            pullRequest.reviews[index].state = "DISMISSED"
        }
    }

    /// Moves GitHub's clock on by `interval`, so later changes are dated that much later.
    func passTime(_ interval: TimeInterval) {
        timePassed += interval
    }

    /// Makes `events` the whole history of review requests on the PR with `id`, as though made
    /// long ago and so not an update now.
    func setRequestEvents(of id: String, _ events: [FakePullRequest.RequestEvent]) throws {
        let index = try require(pullRequests.firstIndex { $0.id == id })
        pullRequests[index].requestEvents = events
    }

    /// Makes `commits`, oldest first, the PR's whole branch onto `base`, as though always so and so
    /// not an update now: for the PRs a fixture checkout holds.
    func setBranch(of id: String, base: String, commits: [FakePullRequest.HistoryCommit]) throws {
        let index = try require(pullRequests.firstIndex { $0.id == id })
        pullRequests[index].baseRefOid = base
        pullRequests[index].headRefOid = try require(commits.last).oid
        pullRequests[index].history = commits
        pullRequests[index].commitCount.totalCount = commits.count
    }

    /// Every PR GitHub has, open or not, listed or not.
    var everyPullRequest: [FakePullRequest] { pullRequests }

    /// Gives each PR in the probe's review-request lookup the request history captured there.
    func replayRequestEvents(fromProbe name: String) throws {
        let probe = try JSONDecoder().decode(RequestsProbe.self, from: Data(contentsOf: projectRoot.appending(path: "probe/\(name)")))
        for node in probe.data.nodes {
            try setRequestEvents(of: node.id, try node.requestEvents.nodes.map { event in
                let reviewer: FakePullRequest.Reviewer = switch event.requestedReviewer.__typename {
                case "Team": .team(try require(event.requestedReviewer.slug))
                default: .user(try require(event.requestedReviewer.login))
                }
                return .init(reviewer: reviewer, createdAt: try Date(event.createdAt, strategy: .iso8601))
            })
        }
    }

    /// Changes the checks on the head commit of the PR with `id`, which GitHub doesn't record as
    /// an update to the PR.
    func setChecks(of id: String, state: String, _ contexts: [FakeCheckContext]) throws {
        let index = try require(pullRequests.firstIndex { $0.id == id })
        pullRequests[index].commits.nodes[0].commit.statusCheckRollup = .init(state: state)
        pullRequests[index].checkContexts = contexts
    }

    /// Changes the checks on the commit merging the PR with `id` made on its base branch, which
    /// GitHub doesn't record as an update to the PR either.
    func setMergeCommitChecks(of id: String, state: String, _ contexts: [FakeCheckContext]) throws {
        let index = try require(pullRequests.firstIndex { $0.id == id })
        try expect(pullRequests[index].state == "MERGED", "only a merged PR has a merge commit")
        pullRequests[index].mergeCommitChecks = (state, contexts)
    }

    /// Sets whether the PR with `id` merges cleanly and can be merged now, which GitHub works
    /// out in the background and doesn't record as an update to the PR.
    func setMergeState(of id: String, _ state: String, mergeable: String = "MERGEABLE") throws {
        let index = try require(pullRequests.firstIndex { $0.id == id })
        pullRequests[index].mergeStateStatus = state
        pullRequests[index].mergeable = mergeable
    }

    /// Makes GitHub run out of time on any status lookup that includes the PR with `id`.
    func slowDownStatus(of id: String) {
        slowStatuses.insert(id)
    }

    /// The PR's head as GitHub has it now.
    func head(of id: String) throws -> String {
        try require(pullRequests.first { $0.id == id }).headRefOid
    }

    func setPollInterval(_ seconds: Int?) {
        pollInterval = seconds
    }

    func refuseNotifications(status: Int) {
        notificationsRefusal = status
    }

    /// Merges the PR. In a GitHub stack, the PR above it is rebased onto its base, as GitHub
    /// does, though the merged PR stays a member; a PR stacked only by branch keeps its base.
    func merge(_ id: String) throws {
        try edit(id) { pullRequest in
            let now = Date.now.formatted(.iso8601)
            pullRequest.state = "MERGED"
            pullRequest.mergedAt = now
            pullRequest.closedAt = now
        }
        let merged = try require(pullRequests.first { $0.id == id })
        guard let stackId = merged.stackId else { return }
        for above in pullRequests where above.stackId == stackId && above.state == "OPEN" && above.baseRefName == merged.headRefName {
            try edit(above.id) { $0.baseRefName = merged.baseRefName }
        }
    }

    /// Stacks the PR with `id` on the one with `parent`: its base becomes that PR's head branch,
    /// and with `linked` GitHub links them in a stack too, as "Create stack" does, putting it
    /// on top of the parent's stack or starting one.
    func stack(_ id: String, on parent: String, linked: Bool = true) throws {
        let below = try require(pullRequests.first { $0.id == parent })
        let stackId = below.stackId ?? "PRS_fake_\(below.number)"
        if linked, below.stackId == nil {
            try edit(parent) { $0.stackId = stackId; $0.stackPosition = 1 }
        }
        let position = (pullRequests.filter { $0.stackId == stackId }.compactMap(\.stackPosition).max() ?? 0) + 1
        try edit(id) { pullRequest in
            pullRequest.baseRefName = below.headRefName
            if linked {
                pullRequest.stackId = stackId
                pullRequest.stackPosition = position
            }
        }
    }

    /// Has each background merge asked for from now say it's still running `times` times when
    /// asked after, before it's done.
    func setAsyncMergeRuns(_ times: Int) {
        asyncMergeRuns = times
    }

    /// Adds the viewer's two stacked PRs captured in `probe/stack.json`, gazette #277 and #278
    /// above it, linked in a GitHub stack, as just updated so the lists' next refresh finds them.
    func addCapturedStack() throws {
        let probe = try JSONDecoder().decode(StackProbe.self, from: Data(contentsOf: projectRoot.appending(path: "probe/stack.json")))
        for captured in [probe.data.repository.bottom, probe.data.repository.top] {
            pullRequests.append(captured)
            try edit(captured.id) { _ in }
        }
    }

    /// As when a PR's repo is deleted, or the viewer loses access to it.
    func delete(_ id: String) {
        pullRequests.removeAll { $0.id == id }
    }

    func fail(with failure: Failure) {
        self.failure = failure
    }

    func recover() {
        failure = nil
    }

    /// Holds requests of this kind as they arrive until released, answering them then with
    /// what GitHub has by that time.
    func hold(_ gate: Gate) {
        held.insert(gate)
    }

    /// Lets the held requests of this kind through, and those after them.
    func release(_ gate: Gate) {
        held.remove(gate)
        for waiter in waiting.removeValue(forKey: gate) ?? [] { waiter.resume() }
    }

    /// Returns once a request of this kind is held at the gate.
    func arrival(of gate: Gate) async {
        while waiting[gate]?.isEmpty ?? true { await Task.yield() }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requestCount += 1
        let url = try require(request.url)
        if url.path() == "/notifications" { return try notifications(request, url) }
        if url.path().contains("/merge-async") { return try asyncMerge(request, url) }
        try expect(url.absoluteString == "https://api.github.com/graphql")
        try expect(request.httpMethod == "POST")

        guard request.value(forHTTPHeaderField: "Authorization") == "bearer \(Self.validToken)" else {
            let body = #"{"message":"Bad credentials","documentation_url":"https://docs.github.com/graphql","status":"401"}"#
            return (Data(body.utf8), httpResponse(url, status: 401))
        }
        switch failure {
        case let .status(status): return (Data(), httpResponse(url, status: status))
        case let .body(data): return (data, httpResponse(url, status: 200))
        case nil: break
        }

        if try JSONDecoder().decode(GraphQLRequest.Query.self, from: try require(request.httpBody)).query.contains("resource(url:") {
            return (try JSONEncoder().encode(try titles(try require(request.httpBody))), httpResponse(url, status: 200))
        }
        let body = try JSONDecoder().decode(GraphQLRequest.self, from: try require(request.httpBody))
        if body.variables.query != nil { try await pass(.search) }
        let isStackLookup = body.query.contains("stack { entries")
        if body.variables.ids != nil, !body.query.contains("contexts"), !isStackLookup, body.query.contains("fragment PullRequestRow") { try await pass(.lookup) }
        if body.variables.number != nil { try await pass(.numberLookup) }
        if body.query.contains("mergePullRequest(") {
            return (try mergePullRequest(try require(body.variables.input)), httpResponse(url, status: 200))
        }
        if body.query.contains("markPullRequestReadyForReview(") {
            return (try markReadyForReview(try require(body.variables.input).pullRequestId), httpResponse(url, status: 200))
        }
        if body.query.contains("changeBase: updatePullRequest(") {
            let change = try JSONDecoder().decode(BaseChangeRequest.self, from: try require(request.httpBody)).variables.input
            return (try changeBase(change), httpResponse(url, status: 200))
        }
        if let ids = body.variables.ids, body.query.contains("contexts"), !isStackLookup, statusLookupCost(ids) > Self.statusLookupBudget {
            statusLookups.append(ids)
            // GitHub's gateway gives up on a query that runs past its time limit.
            return (Data("<html><head><title>502 Bad Gateway</title></head></html>".utf8), httpResponse(url, status: 502))
        }
        let response: any Encodable = if let owner = body.variables.owner, let name = body.variables.name, let number = body.variables.number {
            pullRequest(in: "\(owner)/\(name)", number: number)
        } else if let ids = body.variables.ids, isStackLookup {
            try stackNeighbours(ids)
        } else if let ids = body.variables.ids, body.query.contains("contexts") {
            try statuses(ids)
        } else if let ids = body.variables.ids, body.query.contains("fragment PullRequestRow") {
            try pullRequestRows(ids)
        } else if let ids = body.variables.ids, body.query.contains("reviewRequests") {
            try reviewRequests(ids)
        } else if body.variables.query != nil {
            try search(body.variables)
        } else {
            try viewer(body.query)
        }
        return (try JSONEncoder().encode(response), httpResponse(url, status: 200))
    }

    /// Waits while requests of this kind are held, then fails as `URLSession` does if the
    /// request's task was cancelled meanwhile.
    private func pass(_ gate: Gate) async throws {
        guard held.contains(gate) else { return }
        await withCheckedContinuation { waiting[gate, default: []].append($0) }
        if Task.isCancelled { throw URLError(.cancelled) }
    }

    private func search(_ variables: GraphQLRequest.Variables) throws -> Envelope<SearchPayload> {
        let query = try require(variables.query)
        searches.append(query)
        let search = try require(SearchQuery(query), "Unexpected search: \(query)")
        let results = pullRequests.filter { pullRequest in
            matches(pullRequest, search.who)
                && (!search.openOnly || pullRequest.state == "OPEN")
                && (!search.othersOnly || pullRequest.author?.login != Self.viewer)
                && search.updatedSince.map { updatedAt(pullRequest) >= $0 } ?? true
        }
        let start = try variables.after.map { try require(Int($0)) } ?? 0
        let first = try require(variables.first)
        let end = min(start + min(first, maxPageSize), results.count)
        return Envelope(data: SearchPayload(search: .init(
            pageInfo: .init(hasNextPage: end < results.count, endCursor: end > start ? String(end) : nil),
            nodes: results[start..<end].map { SearchNode(pullRequest: $0, parentId: openParent(of: $0)?.id) }
        )))
    }

    private func notifications(_ request: URLRequest, _ url: URL) throws -> (Data, HTTPURLResponse) {
        let (body, response) = try notificationsResponse(request, url)
        notificationPolls.append(response.statusCode)
        return (body, response)
    }

    private func notificationsResponse(_ request: URLRequest, _ url: URL) throws -> (Data, HTTPURLResponse) {
        try expect(url.absoluteString == "https://api.github.com/notifications?participating=true")
        try expect(request.httpMethod == "GET", "only reads, so nothing is marked as read")
        var headers = pollInterval.map { ["X-Poll-Interval": String($0)] } ?? [:]
        guard request.value(forHTTPHeaderField: "Authorization") == "bearer \(Self.validToken)" else {
            return (Data(#"{"message":"Bad credentials"}"#.utf8), httpResponse(url, status: 401, headers: headers))
        }
        if let notificationsRefusal {
            let body = #"{"message":"Missing the 'notifications' scope.","documentation_url":"https://docs.github.com/rest/activity/notifications#list-notifications-for-the-authenticated-user","status":"403"}"#
            return (Data(body.utf8), httpResponse(url, status: notificationsRefusal, headers: headers))
        }
        // HTTP dates are whole seconds.
        let lastModified = Date(timeIntervalSince1970: (notified.values.max() ?? Self.quietSince).timeIntervalSince1970.rounded(.down))
        headers["Last-Modified"] = httpDate().string(from: lastModified)
        if let since = request.value(forHTTPHeaderField: "If-Modified-Since").flatMap(httpDate().date), lastModified <= since {
            return (Data(), httpResponse(url, status: 304, headers: headers))
        }
        let probe = try JSONSerialization.jsonObject(with: Data(contentsOf: projectRoot.appending(path: "probe/notifications.json")))
        let template = try require((probe as? [[String: Any]])?.first)
        // Newest first, a page of 50.
        let threads = notified.sorted { $0.value > $1.value }.prefix(50).compactMap { id, date in
            pullRequests.first { $0.id == id }.map { notification(from: template, about: $0, at: date) }
        }
        return (try JSONSerialization.data(withJSONObject: threads), httpResponse(url, status: 200, headers: headers))
    }

    private func pullRequestRows(_ ids: [String]) throws -> Envelope<[String: [LookupNode?]]> {
        try expect(ids.count <= 100, "GitHub's nodes lookup takes at most 100 ids")
        pullRequestLookups.append(ids)
        return Envelope(data: ["nodes": ids.map { id in pullRequests.first { $0.id == id }.map(lookupNode) }])
    }

    /// Each PR's row, with every member of its stack, merged ones included, and the open PR whose
    /// head is its base branch, as rows.
    private func stackNeighbours(_ ids: [String]) throws -> Envelope<[String: [StackNode?]]> {
        try expect(ids.count <= 100, "GitHub's nodes lookup takes at most 100 ids")
        stackLookups.append(ids)
        return Envelope(data: ["nodes": ids.map { id in
            pullRequests.first { $0.id == id }.map { pullRequest in
                let members = pullRequest.stackId.map { stackId in
                    pullRequests.filter { $0.stackId == stackId }.sorted { ($0.stackPosition ?? 0) < ($1.stackPosition ?? 0) }
                }
                return StackNode(pullRequest: pullRequest, members: members?.map(lookupNode), parent: openParent(of: pullRequest).map(lookupNode))
            }
        }])
    }

    private func lookupNode(_ pullRequest: FakePullRequest) -> LookupNode {
        LookupNode(pullRequest: pullRequest, parentId: openParent(of: pullRequest)?.id)
    }

    /// The open PR whose head branch is this one's base, in the same repo, as GitHub's
    /// `baseRef { associatedPullRequests(states: OPEN) }` finds it.
    private func openParent(of pullRequest: FakePullRequest) -> FakePullRequest? {
        pullRequests.first {
            $0.state == "OPEN" && $0.id != pullRequest.id && $0.repository.nameWithOwner == pullRequest.repository.nameWithOwner && $0.headRefName == pullRequest.baseRefName
        }
    }

    /// As GitHub answers: a null repo when it has no PRs here, a null PR when none has that
    /// number, each with a `NOT_FOUND` error.
    /// Each aliased `resource` lookup's PR title and state. An issue's URL answers with no
    /// fields and one GitHub doesn't have with null, both without an error, as GitHub's do.
    private func titles(_ body: Data) throws -> Envelope<[String: [String: String]?]> {
        let variables = try JSONDecoder().decode(TitlesRequest.self, from: body).variables
        titleLookups.append(variables.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.compactMap { variables[$0] })
        return Envelope(data: variables.mapValues { url in
            guard let link = URL(string: url).flatMap(PullRequestLink.init(url:)) else {
                return url.contains("/issues/") ? [:] : nil
            }
            return pullRequests.first { $0.repository.nameWithOwner.caseInsensitiveCompare(link.repository) == .orderedSame && $0.number == link.number }.map { ["title": $0.title, "state": $0.state] }
        })
    }

    private func pullRequest(in repository: String, number: Int) -> Envelope<[String: [String: LookupNode?]?]> {
        numberLookups.append("\(repository)#\(number)")
        let inRepository = pullRequests.filter { $0.repository.nameWithOwner.caseInsensitiveCompare(repository) == .orderedSame }
        guard !inRepository.isEmpty else {
            let error = Envelope<[String: [String: LookupNode?]?]>.GraphQLError(type: "NOT_FOUND", path: ["repository"], message: "Could not resolve to a Repository with the name '\(repository)'.")
            return Envelope(data: ["repository": nil], errors: [error])
        }
        guard let found = inRepository.first(where: { $0.number == number }) else {
            let error = Envelope<[String: [String: LookupNode?]?]>.GraphQLError(type: "NOT_FOUND", path: ["repository", "pullRequest"], message: "Could not resolve to a PullRequest with the number of \(number).")
            return Envelope(data: ["repository": ["pullRequest": nil]], errors: [error])
        }
        return Envelope(data: ["repository": ["pullRequest": lookupNode(found)]])
    }

    private func statuses(_ ids: [String]) throws -> Envelope<StatusPayload> {
        try expect(ids.count <= 100, "GitHub's nodes lookup takes at most 100 ids")
        statusLookups.append(ids)
        return Envelope(data: StatusPayload(nodes: ids.map { id in
            pullRequests.first { $0.id == id }.map { pullRequest in
                let rollup = pullRequest.commits.nodes.first?.commit.statusCheckRollup.map { StatusPayload.Rollup(state: $0.state, contexts: .init(nodes: pullRequest.checkContexts)) }
                let mergeCommit = pullRequest.state == "MERGED" ? StatusPayload.Commit(statusCheckRollup: pullRequest.mergeCommitChecks.map {
                    StatusPayload.Rollup(state: $0.state, contexts: .init(nodes: $0.contexts))
                }) : nil
                return StatusPayload.Node(
                    id: id, mergeable: pullRequest.mergeable, mergeStateStatus: pullRequest.mergeStateStatus, reviewDecision: pullRequest.reviewDecision,
                    commits: .init(nodes: [.init(commit: .init(statusCheckRollup: rollup))]), mergeCommit: mergeCommit
                )
            }
        }))
    }

    /// How much of GitHub's time limit looking up the statuses of the PRs with `ids` takes.
    private func statusLookupCost(_ ids: [String]) -> Int {
        ids.reduce(0) { cost, id in
            if slowStatuses.contains(id) { return cost + Self.statusLookupBudget + 1 }
            return cost + (pullRequests.first { $0.id == id }?.checkContexts.count ?? 0)
        }
    }

    /// Merges the PR as GitHub does, refusing as it does when the head has moved from the one
    /// expected or GitHub's merge box wouldn't allow it, in the shape of its `UNPROCESSABLE`
    /// errors.
    private func mergePullRequest(_ input: MergeInput) throws -> Data {
        mergesReceived.append(input)
        func refusal(_ type: String, _ message: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "data": ["mergePullRequest": NSNull()],
                "errors": [["type": type, "path": ["mergePullRequest"], "locations": [["line": 2, "column": 3]], "message": message]],
            ])
        }
        guard let pullRequest = pullRequests.first(where: { $0.id == input.pullRequestId }) else {
            return try refusal("NOT_FOUND", "Could not resolve to a node with the global id of '\(input.pullRequestId)'")
        }
        if pullRequest.stackId != nil {
            return try refusal("UNPROCESSABLE", "This pull request is part of a stack and must be merged using the asynchronous merge REST API.")
        }
        if let expected = input.expectedHeadOid, expected != pullRequest.headRefOid {
            return try refusal("UNPROCESSABLE", "Head branch was modified. Review and try the merge again.")
        }
        guard pullRequest.state == "OPEN", ["CLEAN", "HAS_HOOKS", "UNSTABLE"].contains(pullRequest.mergeStateStatus) else {
            return try refusal("UNPROCESSABLE", "Pull Request is not mergeable")
        }
        try merge(input.pullRequestId)
        return try JSONSerialization.data(withJSONObject: ["data": ["mergePullRequest": ["pullRequest": ["id": input.pullRequestId, "state": "MERGED"]]]])
    }

    /// Moves the PR onto another base branch, as GitHub does, which then works out afresh
    /// whether it can be merged there.
    private func changeBase(_ change: BaseChange) throws -> Data {
        baseChangesReceived.append(change)
        try edit(change.pullRequestId) { pullRequest in
            pullRequest.baseRefName = change.baseRefName
            pullRequest.mergeStateStatus = "UNKNOWN"
        }
        return try JSONSerialization.data(withJSONObject: ["data": ["changeBase": ["pullRequest": ["id": change.pullRequestId]]]])
    }

    /// Takes the PR out of draft as GitHub does, which then works out afresh whether it can be
    /// merged, refusing a PR it can't find in the shape of its `NOT_FOUND` errors.
    private func markReadyForReview(_ id: String) throws -> Data {
        readyForReviewReceived.append(id)
        guard pullRequests.contains(where: { $0.id == id }) else {
            return try JSONSerialization.data(withJSONObject: [
                "data": ["markPullRequestReadyForReview": NSNull()],
                "errors": [["type": "NOT_FOUND", "path": ["markPullRequestReadyForReview"], "locations": [["line": 2, "column": 3]], "message": "Could not resolve to a node with the global id of '\(id)'"]],
            ])
        }
        try edit(id) {
            $0.isDraft = false
            $0.mergeStateStatus = "UNKNOWN"
        }
        return try JSONSerialization.data(withJSONObject: ["data": ["markPullRequestReadyForReview": ["pullRequest": ["id": id, "isDraft": false]]]])
    }

    /// GitHub's asynchronous merge, answering in the shapes its docs give (`probe/merge-async-*`).
    /// Asked to merge, it answers pending with a uuid, or with the merge already under way for
    /// the PR. Asked after one, it's still running `asyncMergeRuns` times; then, as the docs
    /// say, it merges every open PR below in the PR's stack with it, unless the head has moved
    /// from the one expected or the merge box wouldn't allow it.
    private func asyncMerge(_ request: URLRequest, _ url: URL) throws -> (Data, HTTPURLResponse) {
        guard request.value(forHTTPHeaderField: "Authorization") == "bearer \(Self.validToken)" else {
            return (Data(#"{"message":"Bad credentials"}"#.utf8), httpResponse(url, status: 401))
        }
        // repos/<owner>/<name>/pulls/<number>/merge-async[/<uuid>]
        let parts = url.path().split(separator: "/").map(String.init)
        guard parts.count >= 6, parts[0] == "repos", parts[3] == "pulls", parts[5] == "merge-async", let number = Int(parts[4]),
              let pullRequest = pullRequests.first(where: { $0.repository.nameWithOwner == "\(parts[1])/\(parts[2])" && $0.number == number }) else {
            return (Data(#"{"message":"Not Found"}"#.utf8), httpResponse(url, status: 404))
        }
        if parts.count == 7 {
            try expect(request.httpMethod == "GET")
            asyncMergePolls.append(parts[6])
            guard let merge = backgroundMerges[parts[6]], merge.pullRequestId == pullRequest.id else {
                return (Data(#"{"message":"Not Found"}"#.utf8), httpResponse(url, status: 404))
            }
            return (try runBackgroundMerge(uuid: parts[6], merge), httpResponse(url, status: 200))
        }
        try expect(request.httpMethod == "PUT")
        let input = try JSONDecoder().decode(AsyncMergeInput.self, from: try require(request.httpBody))
        asyncMergesReceived.append(input)
        if let (uuid, running) = backgroundMerges.first(where: { $0.value.pullRequestId == pullRequest.id && $0.value.result == nil }) {
            return (try asyncMergeFixture("pending", uuid: uuid, running.input), httpResponse(url, status: 409))
        }
        let uuid = UUID().uuidString.lowercased()
        backgroundMerges[uuid] = BackgroundMerge(pullRequestId: pullRequest.id, input: input, runsLeft: asyncMergeRuns)
        return (try asyncMergeFixture("accepted", uuid: uuid, input), httpResponse(url, status: 202))
    }

    private func runBackgroundMerge(uuid: String, _ merge: BackgroundMerge) throws -> Data {
        if let result = merge.result { return result }
        if merge.runsLeft > 0 {
            backgroundMerges[uuid]?.runsLeft -= 1
            return try asyncMergeFixture("pending", uuid: uuid, merge.input)
        }
        let pullRequest = try require(pullRequests.first { $0.id == merge.pullRequestId })
        let result: Data
        if merge.input.sha.map({ $0 != pullRequest.headRefOid }) ?? false {
            result = try asyncMergeFixture("failed", message: "The head branch was pushed to, so the merge was cancelled.")
        } else if pullRequest.state != "OPEN" || !["CLEAN", "HAS_HOOKS", "UNSTABLE"].contains(pullRequest.mergeStateStatus) {
            result = try asyncMergeFixture("failed")
        } else {
            let below = pullRequests.filter { $0.stackId != nil && $0.stackId == pullRequest.stackId && $0.state == "OPEN" && ($0.stackPosition ?? .max) < (pullRequest.stackPosition ?? 0) }
            for member in below.sorted(by: { ($0.stackPosition ?? 0) < ($1.stackPosition ?? 0) }) + [pullRequest] {
                try self.merge(member.id)
            }
            result = try asyncMergeFixture("merged")
        }
        backgroundMerges[uuid]?.result = result
        return result
    }

    /// The docs' example response of that name, with this merge's details put in.
    private func asyncMergeFixture(_ name: String, uuid: String? = nil, _ input: AsyncMergeInput? = nil, message: String? = nil) throws -> Data {
        let data = try Data(contentsOf: projectRoot.appending(path: "probe/merge-async-\(name).json"))
        var response = try require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        var details = try require(response["details"] as? [String: Any])
        if let uuid { details["uuid"] = uuid }
        if let input {
            details["merge_method"] = input.merge_method ?? "merge"
            details["merge_action"] = input.merge_action ?? "default"
            details["expected_head_sha"] = input.sha
        }
        if let message { details["message"] = message }
        response["details"] = details
        return try JSONSerialization.data(withJSONObject: response)
    }

    private func viewer(_ query: String) throws -> Envelope<[String: [String: String]]> {
        try expect(query.contains("viewer { login }"))
        return Envelope(data: ["viewer": ["login": Self.viewer]])
    }

    private func reviewRequests(_ ids: [String]) throws -> Envelope<NodesPayload> {
        try expect(ids.count <= 100, "GitHub's nodes lookup takes at most 100 ids")
        let nodes = ids.map { id in
            pullRequests.first { $0.id == id }.map { pullRequest in
                NodesPayload.Node(
                    id: id, state: pullRequest.state, reviewRequests: pullRequest.reviewRequestNodes,
                    firstRequestEvents: pullRequest.firstRequestEventNodes, requestEvents: pullRequest.requestEventNodes,
                    latestOpinionatedReviews: pullRequest.verdictNodes, viewerLatestReview: pullRequest.viewerLatestReviewNode,
                    recentCommits: pullRequest.recentCommitNodes, forcePushes: pullRequest.forcePushNodes
                )
            }
        }
        let missing = zip(ids, nodes).enumerated().compactMap { index, pair in
            pair.1 == nil ? Envelope<NodesPayload>.GraphQLError(type: "NOT_FOUND", path: ["nodes", String(index)], message: "Could not resolve to a node with the global id of '\(pair.0)'") : nil
        }
        return Envelope(data: NodesPayload(nodes: nodes), errors: missing.isEmpty ? nil : missing)
    }

    private func matches(_ pullRequest: FakePullRequest, _ who: SearchQuery.Who) -> Bool {
        switch who {
        case .author:
            pullRequest.author?.login == Self.viewer
        case .reviewRequested:
            pullRequest.requestedReviewers.contains { reviewer in
                switch reviewer {
                case let .user(login): login == Self.viewer
                case let .team(slug): viewerTeams.contains(slug)
                }
            }
        case .reviewedBy:
            pullRequest.reviews.contains { $0.login == Self.viewer }
        }
    }

    private func updatedAt(_ pullRequest: FakePullRequest) -> Date {
        (try? Date(pullRequest.updatedAt, strategy: .iso8601)) ?? .distantPast
    }
}

/// A search result node, in GitHub's JSON shape, plus who its review is requested from.
struct FakePullRequest: Codable, Sendable {
    var id: String
    var number: Int
    var title: String
    var url: String
    var isDraft: Bool
    var state: String
    var mergedAt: String?
    var closedAt: String?
    var updatedAt: String
    var reviewDecision: String?
    var headRefName: String
    var baseRefName: String
    var headRefOid: String
    var baseRefOid: String
    var author: Login?
    var repository: Repository
    var commits: Commits
    var commitCount: Count
    var comments: Count
    var reviewThreads: Count
    var requestedReviewers: [Reviewer] = []
    /// Every request for review made on the PR, as its timeline records them.
    var requestEvents: [RequestEvent] = []
    /// Every review submitted on the PR, oldest first.
    var reviews: [Review] = []
    /// The head commit's checks, whether it merges cleanly and whether it can be merged now,
    /// which only a lookup by id asks for.
    var checkContexts: [FakeCheckContext] = []
    /// Once merged, the merge commit's checks: nil until it has any.
    var mergeCommitChecks: (state: String, contexts: [FakeCheckContext])?
    var mergeable = "UNKNOWN"
    var mergeStateStatus = "UNKNOWN"
    /// The GitHub stack it's in and its place there, 1 at the bottom.
    var stackId: String?
    var stackPosition: Int?
    /// The PR's commits, oldest first, the head last.
    var history: [HistoryCommit] = []
    /// When the branch was force-pushed, oldest first.
    var forcePushes: [Date] = []

    struct HistoryCommit: Sendable {
        let oid: String
        let committedDate: Date
    }

    enum Reviewer: Sendable, Equatable {
        case user(String)
        case team(String)
    }

    struct RequestEvent: Sendable {
        let reviewer: Reviewer
        let createdAt: Date
    }

    struct Review: Sendable {
        let login: String
        /// `APPROVED`, `CHANGES_REQUESTED`, `COMMENTED` or `DISMISSED`.
        var state: String
        var submittedAt: Date?
        /// The head it was made on.
        var commit: String?
    }

    struct Login: Codable, Sendable { let login: String }
    struct Repository: Codable, Sendable { let nameWithOwner: String }
    struct Commits: Codable, Sendable { var nodes: [CommitNode] }
    struct CommitNode: Codable, Sendable { var commit: Commit }
    struct Commit: Codable, Sendable { var statusCheckRollup: Rollup? }
    struct Rollup: Codable, Sendable { var state: String }
    struct Count: Codable, Sendable { var totalCount: Int }

    enum CodingKeys: String, CodingKey {
        case id, number, title, url, isDraft, state, mergedAt, closedAt, updatedAt, reviewDecision
        case headRefName, baseRefName, headRefOid, baseRefOid, author, repository, commits
        case commitCount, comments, reviewThreads
    }

    /// The probe's PRs predate asking for `state`, when they were all open, and for commit oids
    /// and counts, which are made up here.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        number = try container.decode(Int.self, forKey: .number)
        title = try container.decode(String.self, forKey: .title)
        url = try container.decode(String.self, forKey: .url)
        isDraft = try container.decode(Bool.self, forKey: .isDraft)
        state = try container.decodeIfPresent(String.self, forKey: .state) ?? "OPEN"
        mergedAt = try container.decodeIfPresent(String.self, forKey: .mergedAt)
        closedAt = try container.decodeIfPresent(String.self, forKey: .closedAt)
        updatedAt = try container.decode(String.self, forKey: .updatedAt)
        reviewDecision = try container.decodeIfPresent(String.self, forKey: .reviewDecision)
        headRefName = try container.decode(String.self, forKey: .headRefName)
        baseRefName = try container.decode(String.self, forKey: .baseRefName)
        headRefOid = try container.decodeIfPresent(String.self, forKey: .headRefOid) ?? fakeOid("head \(id)")
        baseRefOid = try container.decodeIfPresent(String.self, forKey: .baseRefOid) ?? fakeOid("base \(id)")
        author = try container.decodeIfPresent(Login.self, forKey: .author)
        repository = try container.decode(Repository.self, forKey: .repository)
        commits = try container.decode(Commits.self, forKey: .commits)
        commitCount = try container.decodeIfPresent(Count.self, forKey: .commitCount) ?? Count(totalCount: 1)
        comments = try container.decodeIfPresent(Count.self, forKey: .comments) ?? Count(totalCount: 0)
        reviewThreads = try container.decodeIfPresent(Count.self, forKey: .reviewThreads) ?? Count(totalCount: 0)
        // Only a lookup by id or number asks who the PR's review is asked of.
        let requests = try decoder.container(keyedBy: ReviewRequestKeys.self)
        requestedReviewers = try requests.decodeIfPresent(NodesPayload.Connection<NodesPayload.Request>.self, forKey: .reviewRequests)?.nodes
            .compactMap { $0.requestedReviewer.fake } ?? []
        requestEvents = try requests.decodeIfPresent(NodesPayload.Connection<NodesPayload.Event>.self, forKey: .requestEvents)?.nodes
            .compactMap { event in try event.requestedReviewer.fake.map { RequestEvent(reviewer: $0, createdAt: try Date(event.createdAt, strategy: .iso8601)) } } ?? []
        reviews = try requests.decodeIfPresent(NodesPayload.Connection<NodesPayload.Verdict>.self, forKey: .latestOpinionatedReviews)?.nodes
            .compactMap { verdict in
                verdict.author.map { Review(login: $0.login, state: verdict.state, submittedAt: verdict.submittedAt.flatMap { try? Date($0, strategy: .iso8601) }, commit: verdict.commit?.oid) }
            } ?? []
        let stack = try decoder.container(keyedBy: StackKeys.self)
        let entry = try stack.decodeIfPresent(StackEntry.self, forKey: .stackEntry)
        stackId = entry?.stack.id
        stackPosition = entry?.position
        history = [HistoryCommit(oid: headRefOid, committedDate: (try? Date(updatedAt, strategy: .iso8601)) ?? .now)]
    }
}

/// The fields only a lookup of a PR by id or number asks for, beside a search node's.
private enum ReviewRequestKeys: String, CodingKey {
    case reviewRequests, firstRequestEvents, requestEvents, latestOpinionatedReviews, viewerLatestReview, recentCommits, forcePushes
}

/// The stack fields every row has, which the fake works out from its PRs when it serves them.
private enum StackKeys: String, CodingKey {
    case stackEntry, baseRef
}

private struct StackEntry: Codable {
    let position: Int
    let stack: Stack

    struct Stack: Codable { let id: String }
}

/// The open PRs whose head is a PR's base branch, as ids in a row or rows in a stack lookup.
private struct BaseRef<Node: Encodable>: Encodable {
    let associatedPullRequests: EncodedNodes<Node>
}

private struct Identified: Codable { let id: String }

private struct EncodedNodes<Element: Encodable>: Encodable { let nodes: [Element] }

/// A PR as the stack lookup answers for it: its own row, with its stack's members and the open
/// PR its base branch is the head of as rows too.
private struct StackNode: Encodable {
    let pullRequest: FakePullRequest
    /// Nil when it's in no GitHub stack.
    let members: [LookupNode]?
    let parent: LookupNode?

    func encode(to encoder: any Encoder) throws {
        try pullRequest.encode(to: encoder)
        var container = encoder.container(keyedBy: StackKeys.self)
        try container.encode(pullRequest.stackId.map { StackEntry(position: pullRequest.stackPosition ?? 1, stack: .init(id: $0)) }, forKey: .stackEntry)
        try container.encode(BaseRef(associatedPullRequests: .init(nodes: parent.map { [$0] } ?? [])), forKey: .baseRef)
        var stack = encoder.container(keyedBy: Keys.self)
        try stack.encode(members.map { Stack(entries: .init(nodes: $0.map(Entry.init))) }, forKey: .stack)
    }

    enum Keys: String, CodingKey { case stack }
    struct Stack: Encodable { let entries: EncodedNodes<Entry> }
    struct Entry: Encodable { let pullRequest: LookupNode }
}

/// Encodes a row's stack fields: its GitHub stack and place there, and its open parent.
private func encodeStackFields(of pullRequest: FakePullRequest, parentId: String?, to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: StackKeys.self)
    let entry = pullRequest.stackId.map { StackEntry(position: pullRequest.stackPosition ?? 1, stack: .init(id: $0)) }
    try container.encode(entry, forKey: .stackEntry)
    try container.encode(BaseRef(associatedPullRequests: .init(nodes: parentId.map { [Identified(id: $0)] } ?? [])), forKey: .baseRef)
}

private extension FakePullRequest {
    var reviewRequestNodes: NodesPayload.Connection<NodesPayload.Request> {
        .init(nodes: requestedReviewers.map { .init(requestedReviewer: .init($0)) })
    }

    /// Each reviewer's latest approval or request for changes, dismissed or not, in the order
    /// they gave them; comments don't count.
    var verdictNodes: NodesPayload.Connection<NodesPayload.Verdict> {
        let opinionated = reviews.filter { $0.state != "COMMENTED" }
        let latest = opinionated.enumerated().filter { index, review in
            !opinionated[(index + 1)...].contains { $0.login == review.login }
        }
        return .init(nodes: latest.map { _, review in
            .init(state: review.state, author: .init(login: review.login), submittedAt: review.submittedAt?.formatted(.iso8601), commit: review.commit.map { .init(oid: $0) })
        })
    }

    /// The first 10, oldest first, as GitHub returns them to the app's query.
    var firstRequestEventNodes: NodesPayload.Connection<NodesPayload.Event> {
        .init(nodes: requestEvents.sorted { $0.createdAt < $1.createdAt }.prefix(10).map { event in
            .init(createdAt: event.createdAt.formatted(.iso8601), requestedReviewer: .init(event.reviewer))
        })
    }

    /// The last 20, oldest first, as GitHub returns them to the app's query.
    var requestEventNodes: NodesPayload.Connection<NodesPayload.Event> {
        .init(nodes: requestEvents.sorted { $0.createdAt < $1.createdAt }.suffix(20).map { event in
            .init(createdAt: event.createdAt.formatted(.iso8601), requestedReviewer: .init(event.reviewer))
        })
    }

    /// The viewer's latest submitted review of any kind, comments included.
    var viewerLatestReviewNode: NodesPayload.LatestReview? {
        reviews.last { $0.login == FakeGitHub.viewer && $0.state != "PENDING" }.map { review in
            .init(state: review.state, submittedAt: review.submittedAt?.formatted(.iso8601), commit: review.commit.map { .init(oid: $0) })
        }
    }

    /// The last 30 commits, oldest first, as the app's query asks for them.
    var recentCommitNodes: NodesPayload.Connection<NodesPayload.CommitNode> {
        .init(nodes: history.suffix(30).map { .init(commit: .init(oid: $0.oid, committedDate: $0.committedDate.formatted(.iso8601))) })
    }

    /// The last 5 force-pushes, oldest first.
    var forcePushNodes: NodesPayload.Connection<NodesPayload.ForcePush> {
        .init(nodes: forcePushes.suffix(5).map { .init(createdAt: $0.formatted(.iso8601)) })
    }
}

/// A status or check run in GitHub's JSON shape; a `StatusContext` sets `context` and `state`, a
/// `CheckRun` sets `name`, `status`, `conclusion` and `title`.
struct FakeCheckContext: Codable, Sendable {
    let __typename: String
    var name: String?
    var status: String?
    var conclusion: String?
    var title: String?
    var detailsUrl: String?
    var context: String?
    var state: String?
    var description: String?
    var targetUrl: String?

    static func status(_ context: String, _ state: String, description: String? = nil, url: String? = nil) -> FakeCheckContext {
        FakeCheckContext(__typename: "StatusContext", context: context, state: state, description: description, targetUrl: url)
    }

    static func checkRun(_ name: String, status: String, conclusion: String?, title: String? = nil, url: String? = nil) -> FakeCheckContext {
        FakeCheckContext(__typename: "CheckRun", name: name, status: status, conclusion: conclusion, title: title, detailsUrl: url)
    }
}

let projectRoot = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// A start-screen search string, checked against the shapes the app should send: a full load is
/// open PRs only; a refresh asks for every state updated since a whole-second UTC time, except
/// that the search of the viewer's reviews is always of open PRs, and never of their own.
private struct SearchQuery {
    enum Who {
        case author, reviewRequested, reviewedBy
    }

    let who: Who
    let openOnly: Bool
    let othersOnly: Bool
    let updatedSince: Date?

    init?(_ query: String) {
        let pattern = /is:pr (?<open>is:open )?(?<who>author|review-requested|reviewed-by):@me (?<others>-author:@me )?(updated:>=(?<since>\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ) )?sort:updated-desc/
        guard let match = query.wholeMatch(of: pattern) else { return nil }
        who = switch match.who {
        case "author": .author
        case "review-requested": .reviewRequested
        default: .reviewedBy
        }
        openOnly = match.open != nil
        othersOnly = match.others != nil
        updatedSince = match.since.flatMap { try? Date(String($0), strategy: .iso8601) }
        if who == .reviewedBy {
            guard openOnly, othersOnly else { return nil }
        } else {
            guard !othersOnly, openOnly != (updatedSince != nil) else { return nil }
        }
    }
}

private func httpResponse(_ url: URL, status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
    HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers.merging(["Content-Type": "application/json"]) { $1 })!
}

extension FakeGitHub {
    /// When the viewer's newest notification was, before any PR changes.
    static let quietSince = Date(timeIntervalSince1970: 1_791_990_109)
}

/// The probe's notification moved onto `pullRequest`, as updated at `date`.
private func notification(from template: [String: Any], about pullRequest: FakePullRequest, at date: Date) -> [String: Any] {
    let name = pullRequest.repository.nameWithOwner
    let url = "https://api.github.com/repos/\(name)/pulls/\(pullRequest.number)"
    var thread = template
    thread["updated_at"] = date.formatted(.iso8601)
    var subject = template["subject"] as? [String: Any] ?? [:]
    subject["title"] = pullRequest.title
    subject["url"] = url
    subject["latest_comment_url"] = url
    thread["subject"] = subject
    var repository = template["repository"] as? [String: Any] ?? [:]
    repository["full_name"] = name
    repository["name"] = String(name.split(separator: "/").last ?? "")
    thread["repository"] = repository
    return thread
}

/// HTTP's date format, as in `Last-Modified: Wed, 14 Oct 2026 15:01:49 GMT`.
private func httpDate() -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .gmt
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    return formatter
}

private struct ProbeResponse: Decodable {
    let data: Searches

    struct Searches: Decodable {
        let mine: Search
        let toReview: Search
    }

    struct Search: Decodable {
        let nodes: [FakePullRequest]
    }
}

/// `probe/pr-by-number.json`: one PR looked up by repo and number.
private struct NumberProbe: Decodable {
    let data: Payload

    struct Payload: Decodable { let repository: Repository }
    struct Repository: Decodable { let pullRequest: FakePullRequest }
}

/// `probe/stack.json`: two stacked PRs looked up by repo and number.
private struct StackProbe: Decodable {
    let data: Payload

    struct Payload: Decodable { let repository: Repository }
    struct Repository: Decodable {
        let bottom: FakePullRequest
        let top: FakePullRequest
    }
}

/// `probe/pr-status.json`: the status lookup's response for the PRs in `probe/pr-list.json`.
private struct StatusProbe: Decodable {
    let data: StatusPayload
}

private struct StatusPayload: Codable {
    let nodes: [Node?]

    /// The probe predates asking for the merge state and review decision.
    struct Node: Codable {
        let id: String
        let mergeable: String
        let mergeStateStatus: String?
        let reviewDecision: String?
        let commits: Connection<CommitNode>
        var mergeCommit: Commit?
    }

    struct Connection<Element: Codable>: Codable { let nodes: [Element] }
    struct CommitNode: Codable { let commit: Commit }
    struct Commit: Codable { let statusCheckRollup: Rollup? }

    struct Rollup: Codable {
        let state: String
        let contexts: Connection<FakeCheckContext>
    }
}

private struct GraphQLRequest: Decodable {
    let query: String
    let variables: Variables

    /// The query alone, to tell a lookup whose variables are aliases apart from the rest.
    struct Query: Decodable {
        let query: String
    }

    struct Variables: Decodable {
        let query: String?
        let first: Int?
        let after: String?
        let ids: [String]?
        let input: MergeInput?
        let owner: String?
        let name: String?
        let number: Int?
    }
}

/// What a `mergePullRequest` asked for, or a `markPullRequestReadyForReview`, which gives
/// only the id.
struct MergeInput: Codable, Equatable {
    let pullRequestId: String
    let mergeMethod: String?
    let expectedHeadOid: String?
}

/// What an `updatePullRequest` changing a PR's base asked for.
struct BaseChange: Codable, Equatable {
    let pullRequestId: String
    let baseRefName: String
}

private struct BaseChangeRequest: Decodable {
    let variables: Variables

    struct Variables: Decodable {
        let input: BaseChange
    }
}

/// The body of a REST asynchronous merge, in GitHub's names.
struct AsyncMergeInput: Codable, Equatable {
    let sha: String?
    let merge_method: String?
    let merge_action: String?
}

/// A merge GitHub runs in the background, and its answer once done.
private struct BackgroundMerge {
    let pullRequestId: String
    let input: AsyncMergeInput
    var runsLeft: Int
    var result: Data?
}

private struct Envelope<Payload: Encodable>: Encodable {
    let data: Payload
    var errors: [GraphQLError]?

    struct GraphQLError: Encodable {
        let type: String
        /// GitHub mixes field names and indexes; strings are close enough here.
        let path: [String]
        let message: String
    }
}

private struct SearchPayload: Encodable {
    let search: Search

    struct Search: Encodable {
        let pageInfo: PageInfo
        let nodes: [SearchNode]
    }

    struct PageInfo: Encodable {
        let hasNextPage: Bool
        let endCursor: String?
    }
}

private struct NodesPayload: Encodable {
    let nodes: [Node?]

    struct Node: Encodable {
        let id: String
        let state: String
        let reviewRequests: Connection<Request>
        let firstRequestEvents: Connection<Event>
        let requestEvents: Connection<Event>
        let latestOpinionatedReviews: Connection<Verdict>
        let viewerLatestReview: LatestReview?
        let recentCommits: Connection<CommitNode>
        let forcePushes: Connection<ForcePush>
    }

    struct Connection<Element: Codable>: Codable { let nodes: [Element] }

    struct LatestReview: Codable {
        let state: String
        let submittedAt: String?
        let commit: Verdict.Commit?
    }

    struct CommitNode: Codable {
        let commit: Commit

        struct Commit: Codable {
            let oid: String
            let committedDate: String
        }
    }

    struct ForcePush: Codable { let createdAt: String }

    struct Verdict: Codable {
        let state: String
        let author: FakePullRequest.Login?
        /// Missing from probes recorded before the app asked for them.
        let submittedAt: String?
        let commit: Commit?

        struct Commit: Codable { let oid: String }
    }
    struct Request: Codable { let requestedReviewer: Reviewer }

    struct Event: Codable {
        let createdAt: String
        let requestedReviewer: Reviewer
    }

    struct Reviewer: Codable {
        let __typename: String
        let login: String?
        let slug: String?

        init(_ reviewer: FakePullRequest.Reviewer) {
            switch reviewer {
            case let .user(login): self.init(__typename: "User", login: login, slug: nil)
            case let .team(slug): self.init(__typename: "Team", login: nil, slug: slug)
            }
        }

        init(__typename: String, login: String?, slug: String?) {
            self.__typename = __typename
            self.login = login
            self.slug = slug
        }

        /// Nil for a bot or anything else that's never the viewer.
        var fake: FakePullRequest.Reviewer? {
            switch __typename {
            case "User": login.map(FakePullRequest.Reviewer.user)
            case "Team": slug.map(FakePullRequest.Reviewer.team)
            default: nil
            }
        }
    }
}

/// `probe/review-requests.json`: the review-request lookup's response for some to-review PRs.
private struct RequestsProbe: Decodable {
    let data: Payload

    struct Payload: Decodable { let nodes: [Node] }

    struct Node: Decodable {
        let id: String
        let requestEvents: NodesPayload.Connection<NodesPayload.Event>
    }
}

/// A PR as the app's search asks for it, without the counts it fetches only by id.
private struct SearchNode: Encodable {
    let pullRequest: FakePullRequest
    /// The open PR whose head is its base branch.
    let parentId: String?

    func encode(to encoder: any Encoder) throws {
        try pullRequest.encode(to: encoder)
        var container = encoder.container(keyedBy: FakePullRequest.CodingKeys.self)
        try container.encodeNil(forKey: .commitCount)
        try container.encodeNil(forKey: .comments)
        try container.encodeNil(forKey: .reviewThreads)
        try encodeStackFields(of: pullRequest, parentId: parentId, to: encoder)
    }
}

/// A PR as the app looks it up by id or number: a search node's fields, the counts, who its
/// review is asked of, each reviewer's latest verdict and the viewer's latest review with what's
/// happened since.
private struct LookupNode: Encodable {
    let pullRequest: FakePullRequest
    /// The open PR whose head is its base branch.
    let parentId: String?

    func encode(to encoder: any Encoder) throws {
        try pullRequest.encode(to: encoder)
        try encodeStackFields(of: pullRequest, parentId: parentId, to: encoder)
        var container = encoder.container(keyedBy: ReviewRequestKeys.self)
        try container.encode(pullRequest.reviewRequestNodes, forKey: .reviewRequests)
        try container.encode(pullRequest.firstRequestEventNodes, forKey: .firstRequestEvents)
        try container.encode(pullRequest.requestEventNodes, forKey: .requestEvents)
        try container.encode(pullRequest.verdictNodes, forKey: .latestOpinionatedReviews)
        try container.encode(pullRequest.viewerLatestReviewNode, forKey: .viewerLatestReview)
        try container.encode(pullRequest.recentCommitNodes, forKey: .recentCommits)
        try container.encode(pullRequest.forcePushNodes, forKey: .forcePushes)
    }
}

/// A stable 40-hex-digit stand-in for a commit oid.
private func fakeOid(_ seed: String) -> String {
    var hash: UInt64 = 0xcbf29ce484222325
    for byte in seed.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
    let hex = String(hash, radix: 16)
    return String(repeating: "0", count: 40 - hex.count) + hex
}

/// A lookup of PRs' titles, whose variables are the URLs it names, one per alias.
private struct TitlesRequest: Decodable {
    let variables: [String: String]
}
