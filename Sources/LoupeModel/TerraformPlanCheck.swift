import Foundation

/// A CI job planning one Terraform root module ("env"), as a check reports it: a commit status
/// named `terraform/<env>`, whose description gives the plan's counts in Terraform Cloud's
/// words, or CircleCI's own `ci/circleci: <env>-plan` (formerly `plan-<env>`), which gives none,
/// linking the CircleCI
/// job whose log holds the plan.
public struct TerraformPlanCheck: Sendable, Hashable, Identifiable {
    public var name: String
    public var link: CircleCIJobLink
    /// The job's page in CircleCI.
    public var url: URL
    public var state: State

    public init(name: String, link: CircleCIJobLink, url: URL, state: State) {
        self.name = name
        self.link = link
        self.url = url
        self.state = state
    }

    public var id: String { name }

    public enum State: Sendable, Hashable {
        /// Planned, with the counts the check gives, which "has no changes" gives as zero; nil
        /// when its words carry none.
        case planned(TerraformPlanCounts?)
        case planning
        /// Errored or was cancelled, in the check's words.
        case failed(String?)
    }

    public var counts: TerraformPlanCounts? {
        if case let .planned(counts) = state { counts } else { nil }
    }
}

/// When a job still under way was queued and started.
public struct TerraformRunTimes: Sendable, Equatable {
    /// When it was queued, as its check went pending.
    public var queuedAt: Date
    /// When it started running; nil while it's still queued.
    public var planningAt: Date?

    public init(queuedAt: Date, planningAt: Date?) {
        self.queuedAt = queuedAt
        self.planningAt = planningAt
    }

    /// "Started 6 minutes ago (16:13), planning since 16:16", or "…, still queued" before it
    /// plans. Clock times give the day too when it isn't `now`'s.
    public func summary(now: Date = .now, locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        func clock(_ date: Date) -> String {
            let sameDay = calendar.isDate(date, inSameDayAs: now)
            return date.formatted(Date.FormatStyle(date: sameDay ? .omitted : .abbreviated, time: .shortened, locale: locale, timeZone: timeZone))
        }
        let ago = queuedAt.recentOrDated(now: now, locale: locale, timeZone: timeZone)
        let started = ago == clock(queuedAt) ? "Started \(ago)" : "Started \(ago) (\(clock(queuedAt)))"
        return "\(started), " + (planningAt.map { "planning since \(clock($0))" } ?? "still queued")
    }
}

/// How many resources a plan adds, changes, destroys and imports, as Terraform's "Plan:" line
/// counts them: a replacement is one to add and one to destroy.
public struct TerraformPlanCounts: Sendable, Hashable {
    public var add: Int
    public var change: Int
    public var destroy: Int
    public var `import`: Int

    public init(add: Int, change: Int, destroy: Int, import: Int = 0) {
        self.add = add
        self.change = change
        self.destroy = destroy
        self.import = `import`
    }

    public static let zero = TerraformPlanCounts(add: 0, change: 0, destroy: 0)

    public var hasChanges: Bool { add + change + destroy + `import` > 0 }

    public static func + (lhs: Self, rhs: Self) -> Self {
        Self(add: lhs.add + rhs.add, change: lhs.change + rhs.change, destroy: lhs.destroy + rhs.destroy, import: lhs.import + rhs.import)
    }

    /// "8 to add, 1 to change, 1 to destroy", with "1 to import, " first when there are imports.
    public var summary: String {
        (`import` > 0 ? "\(`import`) to import, " : "") + "\(add) to add, \(change) to change, \(destroy) to destroy"
    }

    /// Reads "Terraform plan: 1 to import, 8 to add, 1 to change, 1 to destroy." and "Terraform
    /// plan has no changes."; nil for words with neither.
    public init?(checkDescription text: String) {
        let lowered = text.lowercased()
        let numbers = ["add", "change", "destroy", "import"].map { count(of: $0, in: lowered) }
        if numbers.contains(where: { $0 != nil }) {
            self.init(add: numbers[0] ?? 0, change: numbers[1] ?? 0, destroy: numbers[2] ?? 0, import: numbers[3] ?? 0)
        } else if lowered.contains("no changes") {
            self = .zero
        } else {
            return nil
        }
    }
}

/// The PR's plans taken together, for the sidebar's Terraform row.
public struct TerraformPlansSummary: Sendable, Hashable {
    /// Summed over the plans whose checks give counts.
    public var counts: TerraformPlanCounts
    /// How many envs have a plan.
    public var planned: Int
    public var planning: Int
    public var failed: Int

    /// `counts` gives each check's counts where its own words give none, as from its plan once
    /// read.
    public init(_ checks: [TerraformPlanCheck], counts: (TerraformPlanCheck) -> TerraformPlanCounts? = \.counts) {
        self.counts = checks.compactMap(counts).reduce(.zero, +)
        planned = checks.filter { if case .planned = $0.state { true } else { false } }.count
        planning = checks.filter { $0.state == .planning }.count
        failed = checks.filter { if case .failed = $0.state { true } else { false } }.count
    }
}

extension [CheckContext] {
    /// The checks reporting Terraform plans run on CircleCI, in GitHub's order: those named
    /// `terraform/<env>`, or CircleCI's own `ci/circleci: <env>-plan` or `plan-<env>` for an env
    /// with no such check, whose links lead to a CircleCI job.
    public var terraformPlans: [TerraformPlanCheck] {
        let named = Set(compactMap { $0.terraformPlan(env: $0.env(prefix: "terraform/"), describesPlan: true)?.name.lowercased() })
        return compactMap { context in
            if let plan = context.terraformPlan(env: context.env(prefix: "terraform/"), describesPlan: true) { return plan }
            let job = context.env(prefix: "ci/circleci: ", suffix: "-plan") ?? context.env(prefix: "ci/circleci: plan-")
            guard let plan = context.terraformPlan(env: job, describesPlan: false),
                  !named.contains(plan.name.lowercased()) else { return nil }
            return plan
        }
    }
}

private extension CheckContext {
    /// The env named between `prefix` and `suffix` in the check's name, if it's named so.
    func env(prefix: String, suffix: String = "") -> String? {
        let lowered = name.lowercased()
        guard lowered.hasPrefix(prefix), lowered.hasSuffix(suffix), name.count > prefix.count + suffix.count else { return nil }
        return String(name.dropFirst(prefix.count).dropLast(suffix.count))
    }

    /// The plan this check reports of `env`. CircleCI's own statuses describe the job in words
    /// that say nothing of the plan, so those are dropped.
    func terraformPlan(env: String?, describesPlan: Bool) -> TerraformPlanCheck? {
        guard let env, let string = url, let url = URL(string: string), let link = CircleCIJobLink(url: string) else { return nil }
        let words = describesPlan ? description : nil
        let state: TerraformPlanCheck.State = switch status {
        case .pending: .planning
        case .failure, .neutral: .failed(words)
        case .success: .planned(words.flatMap(TerraformPlanCounts.init(checkDescription:)))
        }
        return TerraformPlanCheck(name: env, link: link, url: url, state: state)
    }
}

/// The number before "to `verb`", as in "8 to add".
private func count(of verb: String, in text: String) -> Int? {
    guard let range = text.range(of: " to \(verb)") else { return nil }
    let digits = text[..<range.lowerBound].reversed().prefix { $0.isNumber }
    return digits.isEmpty ? nil : Int(String(digits.reversed()))
}
