@testable import LoupeFakeGitHub
import Foundation
import LoupeCore
import LoupeInbox
import LoupeModel
import Testing

@MainActor
struct TerraformPlansTests {
    @Test func aPullRequestsPlanJobsListTheirEnvsAndEachOnesPlan() async throws {
        let app = try await ConversationApp()
        let circleCI = FakeCircleCI.fixture()
        let pullRequest = try #require(app.mine.first { $0.repository == "tamarinworks/bedrock" && $0.number == 2193 })
        app.tabs.open(pullRequest)
        let tab = try #require(app.tabs.tab(id: pullRequest.id))

        // Envs whose statuses link no job are left out.
        #expect(tab.terraformPlans.map(\.name) == ["prod-platform", "stage-platform"])
        let summary = TerraformPlansSummary(tab.terraformPlans)
        #expect(summary.counts == TerraformPlanCounts(add: 16, change: 2, destroy: 2))
        #expect(summary.planned == 2)
        tab.showTerraform()
        #expect(tab.shownSection == .terraform)

        // The envs are listed from the checks, and every env's plan is read from its job's log
        // without waiting for one to be chosen.
        let plans = TerraformPlans(client: client(circleCI))
        await plans.show(tab.terraformPlans)
        #expect(plans.selected == nil)
        let read = await circleCI.requests.count
        for check in tab.terraformPlans {
            guard case .loaded(.planned)? = plans.plan(of: check) else {
                Issue.record("expected \(check.name)'s plan read, got \(String(describing: plans.plan(of: check)))")
                return
            }
        }

        // Choosing an env shows the plan already read, as the CLI printed it.
        await plans.select("prod-platform")
        #expect(await circleCI.requests.count == read)
        let prod = try #require(plans.selected)
        guard case let .loaded(.planned(plan))? = plans.plan(of: prod) else {
            Issue.record("expected prod-platform's plan, got \(String(describing: plans.plan(of: prod)))")
            return
        }
        #expect(plan.counts == prod.counts, "the plan agrees with its check")
        let shown = try #require(plans.outline(of: prod)).fullText
        #expect(shown.contains("-/+ module.gazette.aws_service_discovery_service.gazette must be replaced"))
        #expect(shown.contains("~ name = \"gazette\" -> \"gazette-http\" # forces replacement"))
        #expect(shown.contains("+ \"servicediscovery:DiscoverInstances\","))
        #expect(shown.contains("Plan: 8 to add, 1 to change, 1 to destroy."))
        #expect(!shown.contains("Refreshing state"), "only the plan, not what ran before it")

        // A finished job doesn't change, so going back reads nothing again, and the env chosen
        // stays chosen as the checks are listed again.
        await plans.select("stage-platform")
        await plans.select("prod-platform")
        await plans.show(tab.terraformPlans)
        #expect(await circleCI.requests.count == read)
        #expect(plans.selectedId == "prod-platform")

        // Once the checks report no plans there's nothing to show.
        try await app.github.setChecks(of: pullRequest.id, state: "SUCCESS", [.status("ci/circleci: format", "SUCCESS")])
        await app.tabs.lists.refresh()
        #expect(tab.terraformPlans.isEmpty)
        #expect(tab.shownSection == .conversation)
    }

    @Test func afterAPushTheEarlierCommitsPlansStayUntilTheNewOnesStart() async throws {
        let app = try await ConversationApp()
        let pullRequest = try #require(app.mine.first { $0.repository == "tamarinworks/bedrock" && $0.number == 2193 })
        app.tabs.open(pullRequest)
        let tab = try #require(app.tabs.tab(id: pullRequest.id))
        let earlier = tab.terraformPlans
        #expect(earlier.map(\.name) == ["prod-platform", "stage-platform"])
        #expect(!tab.areTerraformPlansStale)
        tab.showTerraform()

        // A push whose CI hasn't yet got to planning keeps the earlier commit's plans, marked.
        try await app.github.push(to: pullRequest.id)
        try await app.github.setChecks(of: pullRequest.id, state: "PENDING", [.status("ci/circleci: format", "PENDING", url: job(0))])
        await app.tabs.lists.refresh()
        #expect(tab.terraformPlans == earlier)
        #expect(tab.areTerraformPlansStale)
        #expect(tab.shownSection == .terraform)

        // Once the new commit's plan jobs report, they're shown in their place.
        try await app.github.setChecks(of: pullRequest.id, state: "PENDING", [
            .status("ci/circleci: format", "SUCCESS", url: job(0)),
            .status("ci/circleci: prod-platform-plan", "PENDING", url: job(1)),
        ])
        await app.tabs.lists.refresh()
        #expect(tab.terraformPlans.map(\.name) == ["prod-platform"])
        #expect(tab.terraformPlans.map(\.state) == [.planning])
        #expect(!tab.areTerraformPlansStale)

        // A commit whose CI finishes without planning anything has no plans to show.
        try await app.github.push(to: pullRequest.id)
        try await app.github.setChecks(of: pullRequest.id, state: "SUCCESS", [.status("ci/circleci: format", "SUCCESS", url: job(0))])
        await app.tabs.lists.refresh()
        #expect(tab.terraformPlans.isEmpty)
        #expect(tab.shownSection == .conversation)
    }

    @Test func aPlansResourcesStartCollapsedAndEachEnvKeepsWhatWasExpanded() async throws {
        let app = try await ConversationApp()
        let pullRequest = try #require(app.mine.first { $0.repository == "tamarinworks/bedrock" && $0.number == 2193 })
        app.tabs.open(pullRequest)
        let tab = try #require(app.tabs.tab(id: pullRequest.id))
        let plans = TerraformPlans(client: client(FakeCircleCI.fixture()))
        await plans.show(tab.terraformPlans)

        await plans.select("prod-platform")
        let prod = try #require(plans.selected)
        let outline = try #require(plans.outline(of: prod))
        #expect(outline.resources.count == 9)
        #expect(plans.expanded(in: prod).isEmpty)
        let shown = outline.shown(expanded: plans.expanded(in: prod)).text.string
        #expect(shown.contains("-/+ module.gazette.aws_service_discovery_service.gazette must be replaced\n    # forces replacement: name"))
        #expect(!shown.contains("desired_count"))

        plans.toggle("module.gazette.aws_ecs_service.grpc", in: prod)
        plans.setCurrent("module.gazette.aws_ecs_service.grpc", in: prod)
        #expect(outline.shown(expanded: plans.expanded(in: prod)).text.string.contains("+ desired_count   = 3"))

        // Another env starts collapsed; going back finds prod as it was left.
        await plans.select("stage-platform")
        let stage = try #require(plans.selected)
        #expect(plans.expanded(in: stage).isEmpty)
        plans.setAllExpanded(true, in: stage)
        #expect(plans.isAllExpanded(in: stage))
        await plans.select("prod-platform")
        #expect(plans.expanded(in: prod) == ["module.gazette.aws_ecs_service.grpc"])
        #expect(plans.current(in: prod) == "module.gazette.aws_ecs_service.grpc")
        #expect(!plans.isAllExpanded(in: prod))
        plans.setAllExpanded(false, in: stage)
        #expect(plans.expanded(in: stage).isEmpty)
    }

    @Test func refreshingAPlanReadsItAgainKeepingWhatWasExpanded() async throws {
        let app = try await ConversationApp()
        let circleCI = FakeCircleCI.fixture()
        let pullRequest = try #require(app.mine.first { $0.repository == "tamarinworks/bedrock" && $0.number == 2193 })
        app.tabs.open(pullRequest)
        let tab = try #require(app.tabs.tab(id: pullRequest.id))
        let plans = TerraformPlans(client: client(circleCI))
        await plans.show(tab.terraformPlans)
        await plans.select("prod-platform")
        let prod = try #require(plans.selected)
        plans.toggle("module.gazette.aws_ecs_service.grpc", in: prod)
        #expect(!plans.isRefreshing(prod))
        let before = await circleCI.requests.count

        await plans.refresh(prod)
        #expect(!plans.isRefreshing(prod))
        #expect(await circleCI.requests.count > before, "asked CircleCI again")
        guard case .loaded(.planned)? = plans.plan(of: prod) else {
            Issue.record("expected the plan, got \(String(describing: plans.plan(of: prod)))")
            return
        }
        #expect(plans.expanded(in: prod) == ["module.gazette.aws_ecs_service.grpc"])
    }

    @Test func eachEnvSaysWhereItsPlanHasGot() async throws {
        let app = try await ConversationApp()
        let circleCI = FakeCircleCI()
        let pullRequest = try #require(app.mine.first { $0.repository == "tamarinworks/bedrock" && $0.number == 2193 })
        try await app.github.setChecks(of: pullRequest.id, state: "PENDING", [
            .status("terraform/edge", "SUCCESS", description: "Terraform plan: 1 to import, 2 to add, 0 to change, 1 to destroy.", url: job(1)),
            .status("terraform/quiet", "SUCCESS", description: "Terraform plan has no changes", url: job(2)),
            .status("terraform/busy", "PENDING", description: "Terraform plan pending", url: job(3)),
            .status("terraform/broken", "FAILURE", description: "Terraform plan errored", url: job(4)),
            .status("terraform/unlinked", "SUCCESS", description: "Terraform plan has no changes"),
            .status("ci/circleci: plan-edge", "SUCCESS", url: job(1)),
        ])
        await app.tabs.lists.refresh()
        app.tabs.open(pullRequest)
        let tab = try #require(app.tabs.tab(id: pullRequest.id))

        #expect(tab.terraformPlans.map(\.name) == ["edge", "quiet", "busy", "broken"])
        #expect(tab.terraformPlans.map(\.state) == [
            .planned(TerraformPlanCounts(add: 2, change: 0, destroy: 1, import: 1)),
            .planned(.zero),
            .planning,
            .failed("Terraform plan errored"),
        ])
        let summary = TerraformPlansSummary(tab.terraformPlans)
        #expect(summary.counts == TerraformPlanCounts(add: 2, change: 0, destroy: 1, import: 1))
        #expect(summary.planned == 2)
        #expect(summary.planning == 1)
        #expect(summary.failed == 1)

        // A job still planning has no plan to read yet; once chosen, it says when it was
        // queued and, after a wait, started. An env without changes isn't read until it's chosen.
        let queued = Date(timeIntervalSince1970: 1_793_635_000)
        await circleCI.add(planJob(3, "busy", outcome: nil, queuedAt: queued, startedAt: nil))
        await circleCI.add(planJob(4, "broken", outcome: "failed", stdout: erroredLog))
        await circleCI.add(planJob(2, "quiet", outcome: "succeeded", stdout: "Terraform has been successfully initialized!\r\n\r\nNo changes. Your infrastructure matches the configuration.\r\n"))
        let plans = TerraformPlans(client: client(circleCI))
        await plans.show(tab.terraformPlans)
        #expect(plans.listed(tab.terraformPlans).map(\.name) == ["broken", "busy", "edge", "quiet"], "by name, with envs without changes last")
        #expect(await !circleCI.requests.contains { $0.hasSuffix("/job/9003") }, "nothing read of the busy env until it's chosen")
        #expect(await !circleCI.requests.contains { $0.hasSuffix("/job/9002") }, "nor of the quiet one")
        await plans.select("busy")
        let busy = try #require(plans.selected)
        #expect(plans.plan(of: busy) == nil)
        #expect(plans.times(of: busy) == TerraformRunTimes(queuedAt: queued, planningAt: nil))

        await circleCI.add(planJob(3, "busy", outcome: nil, queuedAt: queued, startedAt: queued.addingTimeInterval(150)))
        await plans.select("busy")
        #expect(plans.times(of: busy) == TerraformRunTimes(queuedAt: queued, planningAt: queued.addingTimeInterval(150)), "read again as it's shown again")

        // A plan with no changes says so once chosen.
        await plans.select("quiet")
        let quiet = try #require(plans.selected)
        guard case let .loaded(.planned(nothing))? = plans.plan(of: quiet) else {
            Issue.record("expected the quiet env's plan, got \(String(describing: plans.plan(of: quiet)))")
            return
        }
        #expect(nothing == TerraformPlan(resources: []))

        // A failed job shows Terraform's errors from its log.
        await plans.select("broken")
        let broken = try #require(plans.selected)
        guard case let .loaded(.errored(log))? = plans.plan(of: broken) else {
            Issue.record("expected the failed job's errors, got \(String(describing: plans.plan(of: broken)))")
            return
        }
        let shown = TerminalText.attributed(log).string
        #expect(shown.contains("│ Error: Unsupported argument"))
        #expect(shown.contains("│   on main.tf line 12, in resource \"aws_s3_bucket\" \"exports\":"))
        #expect(shown.contains("│ An argument named \"acceleration\" is not expected here."))
        #expect(!shown.contains("Refreshing state"))
    }

    @Test func circleCIsOwnPlanJobStatusesAreCountedFromTheirPlansOnceRead() async throws {
        let app = try await ConversationApp()
        let pullRequest = try #require(app.mine.first { $0.repository == "tamarinworks/bedrock" && $0.number == 2193 })
        try await app.github.setChecks(of: pullRequest.id, state: "PENDING", [
            .status("ci/circleci: format", "SUCCESS", description: "Your tests passed on CircleCI!", url: job(0)),
            .status("ci/circleci: quiet-plan", "SUCCESS", description: "Your tests passed on CircleCI!", url: job(2)),
            .status("ci/circleci: prod-platform-plan", "SUCCESS", description: "Your tests passed on CircleCI!", url: "https://circleci.com/gh/tamarinworks/bedrock/5101"),
            .status("ci/circleci: stage-platform-plan", "PENDING", description: "CircleCI is running your tests", url: "https://circleci.com/gh/tamarinworks/bedrock/5102"),
            .status("ci/circleci: plan-edge", "FAILURE", description: "Your tests failed on CircleCI", url: job(4)),
        ])
        await app.tabs.lists.refresh()
        app.tabs.open(pullRequest)
        let tab = try #require(app.tabs.tab(id: pullRequest.id))

        // Jobs named either way round are read. Their words say nothing of the plan, so a planned env's counts wait for its plan.
        #expect(tab.terraformPlans.map(\.name) == ["quiet", "prod-platform", "stage-platform", "edge"])
        #expect(tab.terraformPlans.map(\.state) == [.planned(nil), .planned(nil), .planning, .failed(nil)])
        let circleCI = FakeCircleCI.fixture()
        await circleCI.add(planJob(2, "quiet", outcome: "succeeded", stdout: "No changes. Your infrastructure matches the configuration.\r\n"))
        let plans = TerraformPlans(client: client(circleCI))
        #expect(plans.summary(of: tab.terraformPlans).counts == .zero)
        #expect(plans.listed(tab.terraformPlans).map(\.name) == ["edge", "prod-platform", "quiet", "stage-platform"])

        // Once read, an env whose plan has no changes moves to the bottom of the list.
        await plans.show(tab.terraformPlans)
        #expect(plans.listed(tab.terraformPlans).map(\.name) == ["edge", "prod-platform", "stage-platform", "quiet"])
        let prod = try #require(tab.terraformPlans.first { $0.name == "prod-platform" })
        #expect(plans.counts(of: prod) == TerraformPlanCounts(add: 8, change: 1, destroy: 1))
        let summary = plans.summary(of: tab.terraformPlans)
        #expect(summary.counts == TerraformPlanCounts(add: 8, change: 1, destroy: 1))
        #expect(summary.planned == 2 && summary.planning == 1 && summary.failed == 1)
    }

    @Test func manyEnvsAreReadAFewAtATimeAndWaitOutCircleCIsRateLimit() async throws {
        let circleCI = FakeCircleCI()
        var contexts: [CheckContext] = []
        for number in 1...9 {
            await circleCI.add(planJob(number, "env\(number)", outcome: "succeeded", stdout: "No changes. Your infrastructure matches the configuration.\r\n"))
            contexts.append(CheckContext(name: "ci/circleci: env\(number)-plan", status: .success, description: "Your tests passed on CircleCI!", url: job(number)))
        }
        await circleCI.limitRate(for: 3)
        let gauge = InFlight()
        let plans = TerraformPlans(client: CircleCIJobs(token: FakeCircleCI.token) { request in
            await gauge.enter()
            try await Task.sleep(for: .milliseconds(20))
            let answer = try await circleCI.send(request)
            await gauge.leave()
            return answer
        })

        await plans.show(contexts.terraformPlans)
        for check in contexts.terraformPlans {
            guard case .loaded(.planned)? = plans.plan(of: check) else {
                Issue.record("expected \(check.name)'s plan read, got \(String(describing: plans.plan(of: check)))")
                return
            }
        }
        #expect(await gauge.peak <= TerraformPlans.concurrentReads)
    }

    @Test func aPendingPlanSaysWhenItStartedAndWhetherItsPlanningYet() {
        let london = TimeZone(identifier: "Europe/London")!
        let locale = Locale(identifier: "en_GB")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = london
        let queued = calendar.date(from: DateComponents(year: 2026, month: 11, day: 2, hour: 16, minute: 13))!
        let now = queued.addingTimeInterval(6 * 60)

        #expect(TerraformRunTimes(queuedAt: queued, planningAt: nil).summary(now: now, locale: locale, timeZone: london) == "Started 6 minutes ago (16:13), still queued")
        #expect(TerraformRunTimes(queuedAt: queued, planningAt: queued.addingTimeInterval(150)).summary(now: now, locale: locale, timeZone: london) == "Started 6 minutes ago (16:13), planning since 16:15")
        #expect(TerraformRunTimes(queuedAt: queued, planningAt: nil).summary(now: queued.addingTimeInterval(86_400), locale: locale, timeZone: london) == "Started yesterday (2 Nov 2026 at 16:13), still queued", "another day's time says which day")
    }

    @Test func withoutATokenItSaysToSignTheCLIIn() async throws {
        let circleCI = FakeCircleCI.fixture()
        let checks = [CheckContext(name: "terraform/prod-platform", status: .success, description: "Terraform plan: 8 to add, 1 to change, 1 to destroy.", url: "https://circleci.com/gh/tamarinworks/bedrock/5101")].terraformPlans
        let plans = TerraformPlans(client: CircleCIJobs(environment: [:], tokenCommand: URL(filePath: "/nonexistent/circleci-token")) { try await circleCI.send($0) })

        await plans.show(checks)
        await plans.select("prod-platform")
        let check = try #require(plans.selected)
        guard case let .failed(failure)? = plans.plan(of: check) else {
            Issue.record("expected no token, got \(String(describing: plans.plan(of: check)))")
            return
        }
        #expect(failure == .signedOut)
        #expect(failure.message.contains("`circleci auth login`"))
        #expect(await circleCI.requests.isEmpty, "nothing is asked without a token")
    }
}

private func client(_ circleCI: FakeCircleCI) -> CircleCIJobs {
    CircleCIJobs(token: FakeCircleCI.token) { try await circleCI.send($0) }
}

private func job(_ number: Int) -> String {
    "https://circleci.com/gh/tamarinworks/bedrock/\(9000 + number)"
}

private func planJob(_ number: Int, _ name: String, outcome: String?, stdout: String = "", queuedAt: Date = FakeCircleCI.Job.startOfFixtures, startedAt: Date? = FakeCircleCI.Job.startOfFixtures) -> FakeCircleCI.Job {
    let id = "00000000-0000-4000-8000-00000000900\(number)"
    let step = FakeCircleCI.Step(number: 102, name: "Plan \(name)", outcome: outcome == "failed" ? "failed" : "succeeded", command: "terraform plan", stdout: stdout)
    return FakeCircleCI.Job(id: id, number: 9000 + number, name: "plan-\(name)", project: "gh/tamarinworks/bedrock", workflow: "00000000-0000-4000-8000-000000009999", outcome: outcome, executions: [[step]], queuedAt: queuedAt, startedAt: startedAt)
}

/// The log of a plan that errored, as Terraform prints its errors in CI.
private let erroredLog = """
\u{1B}[0m\u{1B}[1maws_s3_bucket.reports: Refreshing state... [id=tamarin-reports]\u{1B}[0m\r
\u{1B}[31m╷\u{1B}[0m\u{1B}[0m\r
\u{1B}[31m│\u{1B}[0m \u{1B}[0m\u{1B}[1m\u{1B}[31mError: \u{1B}[0m\u{1B}[0m\u{1B}[1mUnsupported argument\u{1B}[0m\r
\u{1B}[31m│\u{1B}[0m \u{1B}[0m\r
\u{1B}[31m│\u{1B}[0m \u{1B}[0m\u{1B}[0m  on main.tf line 12, in resource "aws_s3_bucket" "exports":\r
\u{1B}[31m│\u{1B}[0m \u{1B}[0m  12:   \u{1B}[4macceleration\u{1B}[0m = true\u{1B}[0m\r
\u{1B}[31m│\u{1B}[0m \u{1B}[0m\r
\u{1B}[31m│\u{1B}[0m \u{1B}[0mAn argument named "acceleration" is not expected here.\r
\u{1B}[31m╵\u{1B}[0m\u{1B}[0m\r
"""

/// The most requests under way at once.
private actor InFlight {
    private var now = 0
    private(set) var peak = 0

    func enter() {
        now += 1
        peak = max(peak, now)
    }

    func leave() {
        now -= 1
    }
}
