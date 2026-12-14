import Foundation

/// How the open PRs Loupe knows of stack on one another. A PR is stacked on the open PR whose
/// head branch is its base branch, in the same repo. Where GitHub has linked PRs in a stack its
/// order is followed, so a PR sits on the open member below it; members since merged drop out,
/// as do merged or closed PRs whatever their branches. A PR can have more than one PR stacked
/// on it only through branches, as GitHub's own stacks are a single line.
public struct PullRequestStacks: Sendable {
    private let byId: [String: PullRequestSummary]
    private let parents: [String: String]
    private let children: [String: [PullRequestSummary]]
    /// Every known member of each GitHub stack, whatever its state, by the stack's id.
    private let gitHubStacks: [String: [PullRequestSummary]]
    /// The merged PRs known, the latest merged from each head branch, by repo and branch.
    private let mergedHeads: [String: PullRequestSummary]

    /// From every PR known, in any list or none; a PR given twice is taken the first time.
    public init(_ pullRequests: [PullRequestSummary]) {
        var byId: [String: PullRequestSummary] = [:]
        var gitHubStacks: [String: [PullRequestSummary]] = [:]
        for pullRequest in pullRequests {
            if let stackId = pullRequest.stackId, gitHubStacks[stackId]?.contains(where: { $0.id == pullRequest.id }) != true {
                gitHubStacks[stackId, default: []].append(pullRequest)
            }
            if pullRequest.state == .open && byId[pullRequest.id] == nil { byId[pullRequest.id] = pullRequest }
        }
        self.gitHubStacks = gitHubStacks
        var mergedHeads: [String: PullRequestSummary] = [:]
        for pullRequest in pullRequests where pullRequest.state == .merged {
            let key = Self.branchKey(pullRequest.repository, pullRequest.headRefName)
            if (mergedHeads[key]?.mergedAt ?? .distantPast) < (pullRequest.mergedAt ?? .distantPast) { mergedHeads[key] = pullRequest }
        }
        self.mergedHeads = mergedHeads
        let open = byId.values.sorted { $0.number < $1.number }
        var parents: [String: String] = [:]
        for pullRequest in open {
            if let parent = Self.parent(of: pullRequest, among: open, byId: byId) { parents[pullRequest.id] = parent.id }
        }
        // A branch loop has no bottom, so none of it counts as stacked.
        for id in parents.keys where Self.isInLoop(id, parents) { parents[id] = nil }
        var children: [String: [PullRequestSummary]] = [:]
        for pullRequest in open {
            if let parent = parents[pullRequest.id] { children[parent, default: []].append(pullRequest) }
        }
        self.byId = byId
        self.parents = parents
        self.children = children
    }

    /// The open PR this one is stacked on, if any.
    public func parent(of pullRequest: PullRequestSummary) -> PullRequestSummary? {
        parents[pullRequest.id].flatMap { byId[$0] }
    }

    /// The open PRs stacked directly on this one, lowest number first.
    public func children(of pullRequest: PullRequestSummary) -> [PullRequestSummary] {
        children[pullRequest.id] ?? []
    }

    /// The open PR at the bottom of the stack below this one, which merges before it; nil when
    /// it isn't stacked on another.
    public func bottom(under pullRequest: PullRequestSummary) -> PullRequestSummary? {
        ancestors(of: pullRequest).last
    }

    /// The merged PR whose head branch is this open PR's base, when it isn't stacked on an open
    /// one: GitHub only moves a PR off a merged branch when the branch is deleted, so merging it
    /// now would merge it into that branch rather than where the branch went.
    public func mergedBase(of pullRequest: PullRequestSummary) -> PullRequestSummary? {
        guard pullRequest.state == .open, parents[pullRequest.id] == nil,
              let merged = mergedHeads[Self.branchKey(pullRequest.repository, pullRequest.baseRefName)],
              merged.baseRefName != pullRequest.baseRefName else { return nil }
        return merged
    }

    /// Whether the PR is stacked on another or has one stacked on it.
    public func isStacked(_ pullRequest: PullRequestSummary) -> Bool {
        parents[pullRequest.id] != nil || children[pullRequest.id] != nil
    }

    /// The whole stack `pullRequest` is in, for its header: every path from the bottom up to a
    /// PR with none on it, a fork's branches lowest number first. Nil when it isn't stacked. A
    /// merged or closed PR, no longer stacked on anything, has its GitHub stack's members as they
    /// were placed, merged ones included, so it still shows what it was part of.
    public func line(through pullRequest: PullRequestSummary) -> StackLine? {
        if pullRequest.state != .open { return formerLine(through: pullRequest) }
        guard byId[pullRequest.id] != nil, isStacked(pullRequest) else { return nil }
        return StackLine(branches: branches(from: bottom(of: pullRequest)), current: pullRequest.id)
    }

    /// `pullRequests`, as a list orders them, with each stack's members brought together where
    /// its first member comes, in stack order from the bottom up, each indented by how many of
    /// those below it in the stack are listed. A stack's members are taken in their order of
    /// listing otherwise, so the group goes where its newest member would.
    public func grouped(_ pullRequests: [PullRequestSummary]) -> [StackedPullRequest] {
        let listed = Set(pullRequests.map(\.id))
        var placed: Set<String> = []
        var grouped: [StackedPullRequest] = []
        for pullRequest in pullRequests where !placed.contains(pullRequest.id) {
            guard isStacked(pullRequest) else {
                placed.insert(pullRequest.id)
                grouped.append(StackedPullRequest(pullRequest: pullRequest, depth: 0, parent: nil))
                continue
            }
            for member in members(from: bottom(of: pullRequest)) where listed.contains(member.id) && !placed.contains(member.id) {
                placed.insert(member.id)
                let entry = pullRequests.first { $0.id == member.id } ?? member
                let depth = ancestors(of: member).count { listed.contains($0.id) }
                grouped.append(StackedPullRequest(pullRequest: entry, depth: depth, parent: parent(of: member)))
            }
        }
        return grouped
    }

    /// A merged or closed PR's GitHub stack in position order, with the PR as given; nil when
    /// it was in none, or none of the others are known.
    private func formerLine(through pullRequest: PullRequestSummary) -> StackLine? {
        guard let stackId = pullRequest.stackId else { return nil }
        let others = (gitHubStacks[stackId] ?? []).filter { $0.id != pullRequest.id }
        guard !others.isEmpty else { return nil }
        let members = (others + [pullRequest]).sorted { ($0.stackPosition ?? .max, $0.number) < ($1.stackPosition ?? .max, $1.number) }
        return StackLine(branches: [members], current: pullRequest.id)
    }

    /// Below this one, nearest first.
    private func ancestors(of pullRequest: PullRequestSummary) -> [PullRequestSummary] {
        var ancestors: [PullRequestSummary] = []
        var current = pullRequest
        while let parent = parent(of: current) {
            ancestors.append(parent)
            current = parent
        }
        return ancestors
    }

    private func bottom(of pullRequest: PullRequestSummary) -> PullRequestSummary {
        ancestors(of: pullRequest).last ?? pullRequest
    }

    /// Each path from the PR up to one with none on it, in the order `members` meets them.
    private func branches(from pullRequest: PullRequestSummary) -> [[PullRequestSummary]] {
        let above = children(of: pullRequest).flatMap(branches)
        return above.isEmpty ? [[pullRequest]] : above.map { [pullRequest] + $0 }
    }

    /// The PR and everything stacked on it, each before those on it.
    private func members(from pullRequest: PullRequestSummary) -> [PullRequestSummary] {
        [pullRequest] + children(of: pullRequest).flatMap(members)
    }

    /// In a GitHub stack, the open member nearest below; failing that, the open PR whose head is
    /// the PR's base, as GitHub said or as the PRs known show.
    private static func parent(of pullRequest: PullRequestSummary, among open: [PullRequestSummary], byId: [String: PullRequestSummary]) -> PullRequestSummary? {
        if let stackId = pullRequest.stackId, let position = pullRequest.stackPosition,
           let below = open.filter({ $0.stackId == stackId && ($0.stackPosition ?? .max) < position }).max(by: { ($0.stackPosition ?? 0) < ($1.stackPosition ?? 0) }) {
            return below
        }
        if let id = pullRequest.stackParentId, let parent = byId[id], parent.id != pullRequest.id {
            return parent
        }
        return open.first {
            $0.id != pullRequest.id && $0.repository.caseInsensitiveCompare(pullRequest.repository) == .orderedSame && $0.headRefName == pullRequest.baseRefName
        }
    }

    private static func branchKey(_ repository: String, _ branch: String) -> String {
        repository.lowercased() + "\n" + branch
    }

    private static func isInLoop(_ id: String, _ parents: [String: String]) -> Bool {
        var seen: Set<String> = [id]
        var current = id
        while let parent = parents[current] {
            if !seen.insert(parent).inserted { return true }
            current = parent
        }
        return false
    }
}

/// A stack seen from one of its PRs: each path from the bottom up to a PR with none on it, one
/// path unless the stack forks.
public struct StackLine: Sendable, Equatable {
    public let branches: [[PullRequestSummary]]
    /// The id of the PR it's seen from.
    public let current: String

    public init(branches: [[PullRequestSummary]], current: String) {
        self.branches = branches
        self.current = current
    }

    /// How many PRs at the start of a branch the branch before it already has: where it forks.
    public func sharedLength(of index: Int) -> Int {
        guard index > 0 else { return 0 }
        return zip(branches[index - 1], branches[index]).prefix { $0.id == $1.id }.count
    }
}

/// A listed PR with its place in its stack, if it's in one.
public struct StackedPullRequest: Sendable, Equatable, Identifiable {
    public let pullRequest: PullRequestSummary
    /// How many of the PRs below it in its stack are listed beside it.
    public let depth: Int
    /// The open PR it's stacked on, listed or not.
    public let parent: PullRequestSummary?

    public var id: String { pullRequest.id }

    public init(pullRequest: PullRequestSummary, depth: Int, parent: PullRequestSummary?) {
        self.pullRequest = pullRequest
        self.depth = depth
        self.parent = parent
    }
}
