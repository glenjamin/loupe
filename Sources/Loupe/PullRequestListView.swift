import AppKit
import LoupeInbox
import LoupeModel
import SwiftUI

/// The start screen: the user's own open PRs beside the ones waiting on their review, or the
/// two as one list of what to do next.
struct PullRequestListView: View {
    let model: PullRequestListModel
    let showsClosed: Bool
    var mode: ListMode = .lists

    var body: some View {
        Group {
            if model.hasStoredLists {
                Group {
                    switch mode {
                    case .lists where model.isSearching && PullRequestList.allCases.allSatisfy({
                        model.pullRequests(in: $0, includingClosed: showsClosed).isEmpty && model.recentlyClosedMatches(in: $0, includingClosed: showsClosed).isEmpty
                    }):
                        NoSearchMatches(text: model.searchText)
                    case .lists:
                        ListsSplit {
                            PullRequestColumn(title: "Mine", list: .mine, showsAuthor: false, showsClosed: showsClosed, model: model)
                        } trailing: {
                            ReviewColumn(showsClosed: showsClosed, model: model)
                        }
                    case .todo:
                        TodoListView(model: model)
                    }
                }
                .safeAreaInset(edge: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        if model.needsCheckoutFolders {
                            CheckoutFoldersBanner(model: model)
                        }
                        if let error = model.error {
                            RefreshErrorBanner(error: error, lastRefreshed: model.lastRefreshed, isLoading: model.isLoading) {
                                Task { await model.refresh() }
                            }
                        }
                    }
                }
            } else if let error = model.error {
                ContentUnavailableView {
                    Label("Couldn't load pull requests", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await model.refresh() } }
                        .disabled(model.isLoading)
                }
            } else {
                ProgressView("Loading pull requests…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}


/// Mine and To review side by side, divided where the viewer last dragged the divider between
/// them. It's kept as Mine's share of the width, so the split holds as the window resizes.
struct ListsSplit<Leading: View, Trailing: View>: View {
    @ViewBuilder let leading: Leading
    @ViewBuilder let trailing: Trailing
    @AppStorage("listsSplit") private var share = 0.5
    /// Mine's share when the drag under way began.
    @State private var dragStart: Double?

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width - 1
            HStack(spacing: 0) {
                leading
                    .frame(width: Self.clamped(width * share, in: width))
                Divider()
                    .overlay {
                        DividerGrip { moved in
                            let start = dragStart ?? share
                            dragStart = start
                            share = Self.clamped(width * start + moved, in: width) / width
                        } ended: {
                            dragStart = nil
                        }
                        .frame(width: Self.grabWidth)
                    }
                    // Over both lists, so either side of the line can be grabbed.
                    .zIndex(1)
                    // A slider to accessibility, which reads and moves the split as one.
                    .accessibilityRepresentation {
                        // Mine's share in whole percent.
                        Slider(value: Binding { (share * 100).rounded() } set: { share = Self.clamped(width * $0 / 100, in: width) / width }, in: 0...100, step: 1)
                            .accessibilityLabel("Divider between the lists")
                            .accessibilityIdentifier("lists-divider")
                    }
                trailing
                    .frame(maxWidth: .infinity)
            }
        }
    }

    /// Narrow enough to give the other list most of the window, wide enough for a row's title.
    private static var minWidth: CGFloat { 280 }
    private static var grabWidth: CGFloat { 8 }

    private static func clamped(_ leadingWidth: CGFloat, in width: CGFloat) -> CGFloat {
        min(max(leadingWidth, minWidth), max(width - minWidth, minWidth))
    }
}


/// Where the lists' divider is grabbed: an AppKit view, so it shows the resize cursor and
/// follows a drag by its events' own positions.
struct DividerGrip: NSViewRepresentable {
    /// How far right the pointer has moved since the drag began, negative for left.
    let moved: (CGFloat) -> Void
    let ended: () -> Void

    func makeNSView(context: Context) -> Grip {
        let grip = Grip()
        updateNSView(grip, context: context)
        return grip
    }

    func updateNSView(_ grip: Grip, context: Context) {
        grip.moved = moved
        grip.ended = ended
    }

    final class Grip: NSView {
        var moved: (CGFloat) -> Void = { _ in }
        var ended: () -> Void = {}
        /// In the window, which stays put as the divider moves under the pointer.
        private var startX: CGFloat?

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            startX = event.locationInWindow.x
        }

        override func mouseDragged(with event: NSEvent) {
            guard let startX else { return }
            moved(event.locationInWindow.x - startX)
        }

        override func mouseUp(with event: NSEvent) {
            startX = nil
            ended()
        }
    }
}

/// In place of the lists when nothing in them matches the search.
struct NoSearchMatches: View {
    let text: String

    var body: some View {
        ContentUnavailableView {
            Label("No pull requests match “\(text.trimmingCharacters(in: .whitespaces))”", systemImage: "magnifyingglass")
        } description: {
            Text("Search matches titles, repos, numbers, authors, branches and requested reviewers. Press Esc to clear it.")
        }
    }
}

/// Shown above lists that couldn't be refreshed, so it's clear how old they are.
/// Above the lists until the folders to search for checkouts are chosen, as on first launch,
/// since no diffs can be shown before then.
struct CheckoutFoldersBanner: View {
    let model: PullRequestListModel

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "folder.badge.questionmark").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("Where are your checkouts?").font(.callout.weight(.semibold))
                Text("Diffs come from local git checkouts. Choose the folders they're in, and Loupe will look in each for one named after a pull request's repository.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("Choose Folders…") {
                chooseCheckoutFolders(startingAt: nil) { try await model.chooseCheckoutFolders($0) }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("checkout-folders-banner")
    }
}

struct RefreshErrorBanner: View {
    let error: String
    let lastRefreshed: Date?
    let isLoading: Bool
    let retry: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                // Each "N ago" label ticks itself, as a tick further up leaves unchanged views be.
                EveryMinute { now in
                    Text(headline(now: now)).font(.callout.weight(.semibold))
                }
                Text(error).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer(minLength: 0)
            Button("Retry", action: retry).disabled(isLoading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func headline(now: Date) -> String {
        guard let lastRefreshed else { return "Couldn't refresh pull requests" }
        return "Couldn't refresh. Showing pull requests from \(lastRefreshed.ago(now: now))."
    }
}

struct PullRequestColumn: View {
    let title: String
    let list: PullRequestList
    let showsAuthor: Bool
    let showsClosed: Bool
    let model: PullRequestListModel
    /// Moved with the arrow keys; Return opens it.
    @State private var selection: PullRequestSummary.ID?
    /// Lists the PRs held back as stale, for this session only.
    @State private var showsStale = false
    /// The stacks whose PRs above the bottom one are hidden, by the bottom PR's id, kept across
    /// launches.
    @AppStorage(foldedStacksKey) private var foldedStackIds = ""

    private var foldedStacks: Binding<Set<String>> { Binding(lines: $foldedStackIds) }

    var body: some View {
        let listing = model.listing(in: list, includingClosed: showsClosed, includingStale: showsStale)
        let pullRequests = listing.map(\.pullRequest)
        let rows = stackRows(listing, folded: model.isSearching ? [] : foldedStacks.wrappedValue)
        let closed = model.recentlyClosedMatches(in: list, includingClosed: showsClosed)
        VStack(alignment: .leading, spacing: 0) {
            Text("\(title) (\(pullRequests.count))")
                .font(.headline)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            if pullRequests.isEmpty && closed.isEmpty {
                Text(model.isSearching ? "No matches" : "Nothing here")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selection) {
                    if pullRequests.isEmpty {
                        Text("No open matches")
                            .foregroundStyle(.secondary)
                            .selectionDisabled()
                    }
                    ForEach(rows) { row in
                        ListedRow(listed: row.listed, list: list, showsAuthor: showsAuthor, model: model, stack: disclosure(for: row, folded: foldedStacks, model: model))
                    }
                    if !closed.isEmpty {
                        RecentlyClosedHeading(count: closed.count)
                        ForEach(closed) { pullRequest in
                            ListedRow(listed: StackedPullRequest(pullRequest: pullRequest, depth: 0, parent: nil), list: list, showsAuthor: showsAuthor, model: model)
                        }
                    }
                }
                .onKeyPress(.return) {
                    guard let pullRequest = (pullRequests + closed).first(where: { $0.id == selection }) else { return .ignored }
                    model.open(pullRequest)
                    return .handled
                }
            }
            let stale = model.staleCount(in: list, includingClosed: showsClosed)
            if stale > 0 {
                StaleToggle(count: stale, isShown: $showsStale)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// To review's PRs in one list, in a section for each stage of the viewer's review, so the
/// stages take only the room their PRs need.
struct ReviewColumn: View {
    let showsClosed: Bool
    let model: PullRequestListModel
    /// Moved with the arrow keys across the sections; Return opens it.
    @State private var selection: PullRequestSummary.ID?
    /// The stages whose PRs held back as stale are listed, for this session only.
    @State private var showingStale: Set<ReviewStage> = []
    /// The stacks whose PRs above the bottom one are hidden, by the bottom PR's id, kept across
    /// launches.
    @AppStorage(foldedStacksKey) private var foldedStackIds = ""

    private var foldedStacks: Binding<Set<String>> { Binding(lines: $foldedStackIds) }

    var body: some View {
        let rows = rows
        List(selection: $selection) {
            ForEach(rows) { row in
                switch row {
                case let .heading(stage, count):
                    // A plain row rather than a section header, which would stay pinned over the rows.
                    Text("\(stage.title) (\(count))")
                        .font(.headline)
                        .padding(.top, stage == ReviewStage.allCases.first ? 0 : 12)
                        .accessibilityAddTraits(.isHeader)
                        .selectionDisabled()
                case .empty:
                    Text(model.isSearching ? "No matches" : "Nothing here")
                        .foregroundStyle(.secondary)
                        .selectionDisabled()
                case let .pullRequest(row):
                    ListedRow(listed: row.listed, list: .toReview, showsAuthor: true, model: model, stack: disclosure(for: row, folded: foldedStacks, model: model))
                case let .stale(stage, count):
                    StaleToggle(count: count, isShown: Binding {
                        showingStale.contains(stage)
                    } set: { shown in
                        if shown { showingStale.insert(stage) } else { showingStale.remove(stage) }
                    })
                    .selectionDisabled()
                }
            }
        }
        .onKeyPress(.return) {
            guard case let .pullRequest(row)? = rows.first(where: { $0.id == selection }) else { return .ignored }
            model.open(row.listed.pullRequest)
            return .handled
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Each stage's heading, then its PRs or a word that it has none, then any toggle for its
    /// stale ones, in one list so the stages take only the room their PRs need.
    private var rows: [ReviewRow] {
        ReviewStage.allCases.flatMap { stage in
            let listing = model.listing(in: .toReview, stage: stage, includingClosed: showsClosed, includingStale: showingStale.contains(stage))
            let stale = model.staleCount(in: .toReview, stage: stage, includingClosed: showsClosed)
            return [.heading(stage, count: listing.count)]
                + (listing.isEmpty ? [.empty(stage)] : stackRows(listing, folded: model.isSearching ? [] : foldedStacks.wrappedValue).map(ReviewRow.pullRequest))
                + (stale > 0 ? [.stale(stage, count: stale)] : [])
        }
    }
}

/// A listed PR's row, which opens it when clicked.
struct ListedRow: View {
    let listed: StackedPullRequest
    let list: PullRequestList
    let showsAuthor: Bool
    let model: PullRequestListModel
    /// Set on a stack's bottom row, to show or hide the PRs stacked on it.
    var stack: StackDisclosure? = nil

    var body: some View {
        let pullRequest = listed.pullRequest
        Button { model.open(pullRequest) } label: {
            PullRequestRow(pullRequest: pullRequest, showsAuthor: showsAuthor, showsReviewRequired: list != .toReview, selfReview: model.selfReview(of: pullRequest), staleRequestedAt: staleRequestedAt(of: pullRequest), verdict: model.verdict(on: pullRequest, in: list), stackedOn: listed.parent, reviewMark: model.reviewMark(on: pullRequest, in: list), stack: stack)
                .padding(.leading, CGFloat(listed.depth) * Self.stackIndent)
        }
        .buttonStyle(.plain)
        .stackAction(stack)
        .contextMenu { CheckoutMenu(repository: pullRequest.repository, model: model) }
    }

    /// How far each PR in a stack is stepped in from the one below it.
    private static let stackIndent: CGFloat = 16

    /// When the viewer was asked to review a PR listed only because the hidden ones are shown,
    /// so its row can say how long it has waited. A verdict's row, or one in Mine, has its own
    /// time instead.
    private func staleRequestedAt(of pullRequest: PullRequestSummary) -> Date? {
        guard list == .toReview, model.isStale(pullRequest, in: list), model.verdict(on: pullRequest, in: list) == nil else { return nil }
        return pullRequest.reviewRequestedAt ?? pullRequest.updatedAt
    }
}

/// Says how many PRs are hidden for being over a month old, and lists or hides them when clicked.
struct StaleToggle: View {
    let count: Int
    @Binding var isShown: Bool

    var body: some View {
        Button(isShown ? "Hide \(count) older than a month" : "\(count) older than a month hidden") {
            isShown.toggle()
        }
        .buttonStyle(.borderless)
        .font(.caption)
        .foregroundStyle(.secondary)
        .background(StaleToggleMarker())
    }
}

/// A row's context menu: its repo's checkout revealed in Finder, or located if not found.
struct CheckoutMenu: View {
    let repository: String
    let model: PullRequestListModel

    var body: some View {
        switch model.checkout(for: repository) {
        case let .found(directory):
            Button("Reveal Checkout in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([directory])
            }
        case .notFound:
            Button("Locate Checkout…") {
                locateCheckout(of: repository, startingAt: model.checkoutSearchRoots.first) { directory in
                    try await model.locateCheckout(for: repository, at: directory)
                }
            }
        case nil:
            EmptyView()
        }
    }
}

struct PullRequestRow: View {
    let pullRequest: PullRequestSummary
    let showsAuthor: Bool
    /// Off where every PR is awaiting the viewer's review, so saying a review is required or
    /// asked for would say nothing.
    let showsReviewRequired: Bool
    /// Set on the viewer's own PR whose current head has been diffed here.
    let selfReview: SelfReview?
    /// Set on a PR whose request for review is old enough to be hidden by default.
    var staleRequestedAt: Date? = nil
    /// The viewer's approval or request for changes, set where that's why the PR is listed.
    var verdict: ReviewState? = nil
    /// The open PR it's stacked on, if any.
    var stackedOn: PullRequestSummary? = nil
    /// Set in To review where the viewer has reviewed the PR.
    var reviewMark: ViewerReviewMark? = nil
    /// Set in the TODO view, saying why the PR is where it is.
    var reason: TodoReason? = nil
    /// Set in the TODO view on the viewer's own PR, saying what's broken besides the reason.
    var problems: [TodoProblem] = []
    /// Set in the TODO view on a stack's row, to show or hide the PRs stacked on it.
    var stack: StackDisclosure? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            // The repo and number lead, as that's how PRs get talked about; the owner is
            // secondary and is the first thing to truncate in a narrow column.
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: "\(repositoryName(pullRequest)) #\(pullRequest.number)")
                    .font(.headline.monospacedDigit())
                    .layoutPriority(1)
                if let reason {
                    TodoReasonBadge(reason: reason)
                }
                ForEach(problems, id: \.self) { problem in
                    Badge(text: problem.label, tint: .diffDanger)
                }
                // The reason or problems may already say it.
                if reason != .draft {
                    StateBadge(pullRequest: pullRequest, showsOpen: false)
                }
                if reason != .approvedConflicts, !problems.contains(.conflicts) {
                    ConflictsBadge(pullRequest: pullRequest)
                }
                // GitHub's verdict repeats the viewer's when they're the same.
                if showsReviewRequired || ([.approved, .changesRequested].contains(pullRequest.reviewDecision) && pullRequest.reviewDecision?.rawValue != verdict?.rawValue) {
                    ReviewDecisionLabel(decision: pullRequest.reviewDecision, requestedReviewers: pullRequest.requestedReviewers)
                }
                if let reviewMark {
                    EveryMinute { now in
                        ViewerReviewBadge(mark: reviewMark, now: now)
                    }
                }
                SelfReviewBadge(selfReview: selfReview)
                if let stackedOn {
                    StackedOnLabel(parent: stackedOn)
                }
                stack
                Text(owner)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                // When and how it's doing stay whole; the badges are cut first.
                HStack(spacing: 8) {
                    // Each "N ago" label ticks itself, as a tick further up leaves unchanged views be.
                    if let staleRequestedAt {
                        EveryMinute { now in
                            Text("requested \(staleRequestedAt.ago(now: now))")
                                .foregroundStyle(.tertiary)
                        }
                    }
                    if let checks = pullRequest.checks {
                        ChecksIcon(state: checks, contexts: pullRequest.checkContexts)
                    }
                    EveryMinute { now in
                        Text(pullRequest.updatedAt.ago(now: now))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize()
                .layoutPriority(2)
            }
            .lineLimit(1)
            titleLine
                .lineLimit(2)
        }
        .padding(.vertical, 3)
        .opacity(pullRequest.state == .open ? 1 : 0.55)
        .contentShape(Rectangle())
    }

    /// The title, led by its author where the list shows authors.
    private var titleLine: Text {
        guard showsAuthor, let author = pullRequest.author else { return Text(pullRequest.title) }
        return Text(verbatim: "\(author) · ").foregroundStyle(.secondary) + Text(pullRequest.title)
    }

    private var owner: String {
        pullRequest.repository.split(separator: "/").first.map(String.init) ?? ""
    }
}

struct Badge: View {
    let text: String
    let tint: Color
    /// Said after the text, in the attention colour, for what's changed about it.
    var aside: String? = nil

    var body: some View {
        label
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(.quaternary, in: Capsule())
    }

    private var label: Text {
        guard let aside else { return Text(text) }
        return Text(text) + Text(verbatim: " · \(aside)").foregroundStyle(.diffAttention)
    }
}

/// Merged, closed or draft; open only where asked, as lists mostly hold open PRs.
struct StateBadge: View {
    let pullRequest: PullRequestSummary
    let showsOpen: Bool

    var body: some View {
        switch pullRequest.state {
        case .merged: Badge(text: "Merged", tint: PullRequestStatus.merged.tint)
        case .closed: Badge(text: "Closed", tint: PullRequestStatus.closed.tint)
        case .open, .unknown:
            if pullRequest.isDraft {
                Badge(text: "Draft", tint: PullRequestStatus.draft.tint)
            } else if showsOpen {
                Badge(text: "Open", tint: PullRequestStatus.open.tint)
            }
        }
    }
}

/// Shown only when GitHub says the PR conflicts with its base; nothing while it's still working
/// that out. On an open PR's tab, resting on it lists the conflicting files.
struct ConflictsBadge: View {
    let pullRequest: PullRequestSummary
    var tab: PullRequestTab? = nil

    var body: some View {
        if pullRequest.mergeable == .conflicting {
            if let tab {
                Badge(text: "Conflicts", tint: PullRequestStatus.conflicts.tint)
                    .background(HoverPopoverAnchor(content: ConflictsPopoverContent(tab: tab)))
                    .accessibilityIdentifier("conflicts-badge")
            } else {
                Badge(text: "Conflicts", tint: PullRequestStatus.conflicts.tint)
                    .help("This branch has conflicts that must be resolved before it can be merged")
            }
        }
    }
}

/// Shown on the viewer's own PR once they've marked every file to review viewed, so it's ready
/// for others to review. Known only to Loupe; nothing changes on GitHub.
struct SelfReviewedBadge: View {
    let isSelfReviewed: Bool
    /// Set on a PR whose request for review is old enough to be hidden by default.
    var staleRequestedAt: Date? = nil

    var body: some View {
        if isSelfReviewed {
            Badge(text: "Self-reviewed", tint: .diffSuccess)
                .help("You've marked every file to review as viewed, so it's ready for others to review")
        }
    }
}

/// How far the viewer has reviewed their own PR: "Self-reviewed" once done, and quietly how many
/// files are viewed while part way, so a PR nearly ready for others shows it. Nothing before the
/// first file is viewed.
struct SelfReviewBadge: View {
    let selfReview: SelfReview?

    var body: some View {
        if let selfReview, selfReview.isComplete {
            SelfReviewedBadge(isSelfReviewed: true)
        } else if let selfReview, selfReview.viewed > 0 {
            Badge(text: "Self-reviewed \(selfReview.viewed) of \(selfReview.total)", tint: .secondary)
                .help(Text(verbatim: "You've marked \(selfReview.viewed) of the \(selfReview.total) files to review as viewed"))
        }
    }
}

/// What the viewer's reviews of a PR in To review come to: "You approved", "You requested
/// changes" or "You commented", with "· updated" once there's been a push or a request to look
/// again since their latest review, so what needs another look stands out while the verdict
/// stays readable. Its tooltip says when, and what's changed.
struct ViewerReviewBadge: View {
    let mark: ViewerReviewMark
    /// What the tooltip's "N ago" is from.
    var now: Date = .now

    var body: some View {
        Badge(text: title, tint: tint, aside: mark.isUpdated ? "updated" : nil)
            .help(tooltip)
    }

    private var title: String {
        switch mark.kind {
        case .approved: "You approved"
        case .changesRequested: "You requested changes"
        case .commented: "You commented"
        case .dismissed: "You reviewed"
        }
    }

    private var tint: Color {
        switch mark.kind {
        case .approved: PullRequestStatus.approved.tint
        case .changesRequested: PullRequestStatus.changesRequested.tint
        case .commented, .dismissed: .secondary
        }
    }

    /// e.g. "You approved this 2 days ago. Since then: 2 commits pushed, the newest committed
    /// 3 hours ago; you were asked to review it again 1 hour ago."
    private var tooltip: String {
        var said = switch mark.kind {
        case .approved: "You approved this"
        case .changesRequested: "You requested changes"
        case .commented: "You commented on this"
        case .dismissed: "You reviewed this"
        }
        said += when(mark.givenAt)
        if let reviewedAt = mark.reviewedAt, reviewedAt != mark.givenAt {
            said += ", and last reviewed it\(when(reviewedAt))"
        }
        if mark.kind == .dismissed {
            said += ", but your review was dismissed"
        }
        guard mark.isUpdated else {
            return switch mark.kind {
            case .approved: "\(said), with no changes since; it's waiting to be merged"
            case .changesRequested: "\(said), with no changes since; it's waiting on its author"
            case .commented, .dismissed: "\(said), with no changes since"
            }
        }
        return "\(said). Since then: \(mark.updates.map(describe).joined(separator: "; "))."
    }

    private func describe(_ update: ViewerReviewMark.Update) -> String {
        switch update {
        case let .commits(count, lastCommittedAt):
            guard count > 1 else { return "a commit pushed" + (lastCommittedAt.map { ", committed\(when($0))" } ?? "") }
            return "\(count) commits pushed" + (lastCommittedAt.map { ", the newest committed\(when($0))" } ?? "")
        case let .forcePushed(at): return "force-pushed\(when(at))"
        case .changed: return "new commits pushed"
        case let .reRequested(at): return "you were asked to review it again\(when(at))"
        }
    }

    private func when(_ date: Date?) -> String {
        date.map { " \($0.recentOrDated(now: now))" } ?? ""
    }
}

/// Where the PR's review stands: GitHub's verdict once reviewed, otherwise who's been asked,
/// or that a review is required when no one has been.
struct ReviewDecisionLabel: View {
    /// Nil when the base branch doesn't require reviews.
    let decision: ReviewDecision?
    /// Nil until fetched.
    let requestedReviewers: [RequestedReviewer]?

    var body: some View {
        switch decision {
        case .approved: Badge(text: "Approved", tint: PullRequestStatus.approved.tint)
        case .changesRequested: Badge(text: "Changes requested", tint: PullRequestStatus.changesRequested.tint)
        case .reviewRequired, .unknown, nil:
            let names = (requestedReviewers ?? []).compactMap(\.name)
            if !names.isEmpty {
                Badge(text: "Review requested: \(names.joined(separator: ", "))", tint: .diffAttention)
                    .help(decision == .reviewRequired ? "Waiting on a review from those asked; one is required before this can be merged" : "Waiting on a review from those asked")
            } else if decision == .reviewRequired {
                Badge(text: "Review required", tint: .diffAttention)
                    .help("A review is required before this can be merged")
            }
        }
    }
}

/// The head commit's overall check state as a bare glyph; resting the pointer on it opens a
/// popover listing each check, as github.com's does.
struct ChecksIcon: View {
    let state: CheckState
    /// Empty until looked up, when the popover only names the overall state.
    let contexts: [CheckContext]

    var body: some View {
        glyph
            .fontWeight(.semibold)
            .background(HoverPopoverAnchor(content:ChecksPopoverContent(state: state, contexts: contexts)))
    }

    @ViewBuilder private var glyph: some View {
        switch state {
        case .success: Image(systemName: "checkmark").foregroundStyle(.diffSuccess)
        case .failure, .error: Image(systemName: "xmark").foregroundStyle(.diffDanger)
        case .pending, .expected: Image(systemName: "clock").foregroundStyle(.orange)
        case .unknown: Image(systemName: "questionmark").foregroundStyle(.secondary)
        }
    }
}

/// Which PR a stacked one sits on, beside GitHub's stack icon.
struct StackedOnLabel: View {
    let parent: PullRequestSummary

    var body: some View {
        Label {
            Text(verbatim: "on #\(parent.number)")
        } icon: {
            Image(systemName: "square.stack.3d.up")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .help("Stacked on \(repositoryName(parent)) #\(parent.number), \(parent.title)")
    }
}

/// Lets the snapshot run find the To review column's caption to click.
struct StaleToggleMarker: NSViewRepresentable {
    final class Marker: NSView {}

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {}
}


private extension ReviewStage {
    var title: String {
        switch self {
        case .toReview: "To review"
        case .reviewing: "Reviewing"
        case .approved: "Approved"
        }
    }
}

/// A row of To review's list. Each has an id of its own, the PR's for a PR, so as a refresh
/// moves PRs between stages AppKit's table is told plainly which row went where, which it
/// needs to keep its rows' heights straight.
private enum ReviewRow: Identifiable {
    case heading(ReviewStage, count: Int)
    case empty(ReviewStage)
    case pullRequest(StackRow)
    case stale(ReviewStage, count: Int)

    var id: String {
        switch self {
        case let .heading(stage, _): "heading-\(stage)"
        case let .empty(stage): "empty-\(stage)"
        case let .pullRequest(row): row.id
        case let .stale(stage, _): "stale-\(stage)"
        }
    }
}

/// Over the merged and closed PRs a search finds, set apart from the open ones.
struct RecentlyClosedHeading: View {
    let count: Int

    var body: some View {
        Text("Merged and closed this month (\(count))")
            .font(.headline)
            .padding(.top, 12)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("recently-closed")
            .selectionDisabled()
    }
}

/// A listed PR as a list draws it: on a stack's bottom row, how many PRs are stacked above it.
private struct StackRow: Identifiable {
    let listed: StackedPullRequest
    let stackAbove: Int?

    var id: String { listed.id }
}

/// The listing's rows, leaving out the PRs above each folded stack's bottom one. A stack's
/// listed PRs follow its bottom one, stepped in.
private func stackRows(_ listing: [StackedPullRequest], folded: Set<String>) -> [StackRow] {
    var rows: [StackRow] = []
    var index = listing.startIndex
    while index < listing.endIndex {
        let bottom = listing[index]
        let above = listing[(index + 1)...].prefix { $0.depth > 0 }
        rows.append(StackRow(listed: bottom, stackAbove: above.isEmpty ? nil : above.count))
        if !folded.contains(bottom.id) { rows += above.map { StackRow(listed: $0, stackAbove: nil) } }
        index += 1 + above.count
    }
    return rows
}

/// The "+N stacked" control on a stack's bottom row; a search holds it open.
@MainActor
private func disclosure(for row: StackRow, folded: Binding<Set<String>>, model: PullRequestListModel) -> StackDisclosure? {
    row.stackAbove.map { count in
        StackDisclosure(count: count, isExpanded: model.isSearching || !folded.wrappedValue.contains(row.id), isHeldOpen: model.isSearching) {
            if folded.wrappedValue.contains(row.id) { folded.wrappedValue.remove(row.id) } else { folded.wrappedValue.insert(row.id) }
        }
    }
}

/// The defaults key holding the lists' folded stacks.
private let foldedStacksKey = "foldedStacks"

extension Binding where Value == Set<String> {
    /// A set of ids kept as a string of one id per line, as the user defaults hold them.
    init(lines: Binding<String>) {
        self.init(
            get: { Set(lines.wrappedValue.split(separator: "\n").map(String.init)) },
            set: { lines.wrappedValue = $0.sorted().joined(separator: "\n") }
        )
    }
}
