import Foundation
import LoupeCore
import LoupeModel

/// What a PR's plan jobs planned, for its Terraform pane: each env its checks report a plan for,
/// and each one's plan, read from its CircleCI job's log and kept.
@Observable
@MainActor
public final class TerraformPlans {
    public enum Loading: Sendable {
        case loading
        case loaded(TerraformRunPlan)
        case failed(CircleCIJobs.Failure)
    }

    /// The checks the envs are listed from.
    public private(set) var checks: [TerraformPlanCheck] = []
    public private(set) var selectedId: TerraformPlanCheck.ID?
    /// By job link.
    private var plans: [String: Loading] = [:]
    /// The jobs whose plans are being read again, still showing what was read before.
    private var refreshing: Set<String> = []
    /// When each job still planning was queued and started, by job link, as last read.
    private var times: [String: TerraformRunTimes] = [:]
    /// Each finished plan's rows, by job link, made once it's read.
    private var outlines: [String: TerraformPlanOutline] = [:]
    /// Which resources of each job's plan are expanded and which row the keys act on, kept while
    /// the tab lives so going back to an env finds it as it was left.
    private var folds: [String: Fold] = [:]

    private struct Fold {
        var expanded: Set<String> = []
        var current: String?
    }

    private let client: CircleCIJobs

    public init(client: CircleCIJobs) {
        self.client = client
    }

    public var selected: TerraformPlanCheck? {
        checks.first { $0.id == selectedId }
    }

    public func plan(of check: TerraformPlanCheck) -> Loading? {
        plans[check.key]
    }

    /// Whether reading the plan from CircleCI failed.
    public func couldntRead(_ check: TerraformPlanCheck) -> Bool {
        if case .failed? = plans[check.key] { true } else { false }
    }

    /// What the plan adds, changes and destroys: as its check says, or as its plan says once
    /// read when the check doesn't.
    public func counts(of check: TerraformPlanCheck) -> TerraformPlanCounts? {
        if let counts = check.counts { return counts }
        guard case .planned = check.state, case let .loaded(.planned(plan))? = plans[check.key] else { return nil }
        return plan.counts
    }

    /// `checks` in the order the pane lists them: by name, but with the envs known to have no
    /// changes last, so those with something to review come first.
    public func listed(_ checks: [TerraformPlanCheck]) -> [TerraformPlanCheck] {
        let sorted = checks.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let unchanged = sorted.filter { counts(of: $0)?.hasChanges == false }
        return sorted.filter { counts(of: $0)?.hasChanges != false } + unchanged
    }

    /// The plans of `checks` taken together, with the counts of those whose checks give none
    /// once their plans are read.
    public func summary(of checks: [TerraformPlanCheck]) -> TerraformPlansSummary {
        TerraformPlansSummary(checks, counts: counts(of:))
    }

    /// When a run still planning was queued and started planning, once read.
    public func times(of check: TerraformPlanCheck) -> TerraformRunTimes? {
        times[check.key]
    }

    /// The plan as rows of resources, once it's read and if it planned.
    public func outline(of check: TerraformPlanCheck) -> TerraformPlanOutline? {
        outlines[check.key]
    }

    /// The resources expanded in the plan; each starts collapsed.
    public func expanded(in check: TerraformPlanCheck) -> Set<String> {
        folds[check.key]?.expanded ?? []
    }

    /// The resource whose row the keys act on, if one has been picked.
    public func current(in check: TerraformPlanCheck) -> String? {
        folds[check.key]?.current
    }

    public func setCurrent(_ id: String?, in check: TerraformPlanCheck) {
        folds[check.key, default: Fold()].current = id
    }

    public func setExpanded(_ ids: Set<String>, _ isExpanded: Bool, in check: TerraformPlanCheck) {
        if isExpanded {
            folds[check.key, default: Fold()].expanded.formUnion(ids)
        } else {
            folds[check.key, default: Fold()].expanded.subtract(ids)
        }
    }

    public func toggle(_ id: String, in check: TerraformPlanCheck) {
        setExpanded([id], !expanded(in: check).contains(id), in: check)
    }

    /// Expands or collapses every resource in the plan.
    public func setAllExpanded(_ isExpanded: Bool, in check: TerraformPlanCheck) {
        guard let outline = outline(of: check) else { return }
        setExpanded(Set(outline.resources.map(\.id)), isExpanded, in: check)
    }

    /// Whether every resource of the plan is expanded, so there's nothing more to expand.
    public func isAllExpanded(in check: TerraformPlanCheck) -> Bool {
        guard let outline = outline(of: check) else { return false }
        return expanded(in: check).isSuperset(of: outline.resources.map(\.id))
    }

    /// Lists the envs `checks` report, keeping the one chosen if it's still among them, and
    /// reads the plan of every env that may have changes whose job is new, a few at a time in
    /// the order they're listed so as to stay within CircleCI's rate limit, each shown as it
    /// arrives. An env whose check says it has no changes is read once it's chosen, as CI may
    /// plan every env on every PR.
    public func show(_ checks: [TerraformPlanCheck]) async {
        self.checks = checks
        if selected == nil { selectedId = nil }
        var queue = listed(checks).filter { $0.counts?.hasChanges != false || $0.id == selectedId }[...]
        await withTaskGroup(of: Void.self) { group in
            for check in queue.prefix(Self.concurrentReads) { group.addTask { await self.load(check) } }
            queue = queue.dropFirst(Self.concurrentReads)
            while await group.next() != nil, let check = queue.popFirst() {
                group.addTask { await self.load(check) }
            }
        }
    }

    /// How many plans are read at once.
    public static let concurrentReads = 4

    /// Whether the plan is being read again, while what was read before stays shown.
    public func isRefreshing(_ check: TerraformPlanCheck) -> Bool {
        refreshing.contains(check.key)
    }

    /// Reads the plan again from CircleCI, keeping what was read before and what's expanded until
    /// the new one arrives.
    public func refresh(_ check: TerraformPlanCheck) async {
        guard check.state != .planning, !refreshing.contains(check.key) else { return }
        guard case .loaded? = plans[check.key] else {
            plans[check.key] = nil
            await load(check)
            return
        }
        refreshing.insert(check.key)
        defer { refreshing.remove(check.key) }
        await read(check)
    }

    public func select(_ id: TerraformPlanCheck.ID?) async {
        selectedId = id
        if let selected { await load(selected) }
    }

    /// Asks again for whatever couldn't be read, as after `circleci auth login`.
    public func retry() async {
        plans = plans.filter { if case .failed = $0.value { false } else { true } }
        await show(checks)
    }

    private func load(_ check: TerraformPlanCheck) async {
        // A job still planning has no plan to read; its check says when it's done. The chosen
        // one's times are read each time it's shown, as it moves from queued to running. One
        // read before it had finished is read again.
        guard check.state != .planning else {
            if check.id == selectedId { await readTimes(check) }
            return
        }
        switch plans[check.key] {
        case nil, .loaded(.unfinished)?: break
        default: return
        }
        plans[check.key] = .loading
        await read(check)
    }

    /// Left unsaid if they can't be read; the pane says it's planning either way.
    private func readTimes(_ check: TerraformPlanCheck) async {
        if let read = try? await client.times(of: check) { times[check.key] = read }
    }

    private func read(_ check: TerraformPlanCheck) async {
        do {
            let plan = try await client.plan(of: check)
            outlines[check.key] = if case let .planned(planned) = plan { TerraformPlanOutline(planned) } else { nil }
            plans[check.key] = .loaded(plan)
        } catch {
            // A read given up on, as when the PR's tab is left, is read again when next shown.
            if Task.isCancelled {
                if case .loading? = plans[check.key] { plans[check.key] = nil }
            } else {
                plans[check.key] = .failed(error)
            }
        }
    }
}

private extension TerraformPlanCheck {
    /// Its job's link, which a new run of the job changes.
    var key: String { url.absoluteString }
}
