import Foundation
import LoupeModel

/// What a plan job came to.
public enum TerraformRunPlan: Sendable, Equatable {
    case planned(TerraformPlan)
    /// The job failed; Terraform's errors from its log, or the end of the log when it has none.
    case errored(log: String)
    /// The job hasn't finished, or never will: CircleCI's word for where it is.
    case unfinished(status: String)
}

extension CircleCIJobs {
    /// The plan a check's job printed: read from the log of the first step that printed one once
    /// the job succeeded, or the errors of the steps that failed.
    public func plan(of check: TerraformPlanCheck) async throws(Failure) -> TerraformRunPlan {
        let job = try await job(linkedBy: check.link, name: check.name)
        guard let outcome = job.outcome else { return .unfinished(status: "running") }
        if outcome == "succeeded" {
            for step in job.steps where step.execution == 0 && step.command != nil {
                if let plan = TerraformPlan(log: try await output(of: step, in: job)) { return .planned(plan) }
            }
            throw .failed("The job's log has no Terraform plan in it.")
        }
        guard !job.failedSteps.isEmpty else { return .unfinished(status: outcome) }
        var logs: [String] = []
        for step in job.failedSteps {
            logs.append(TerraformLog.errors(in: try await output(of: step, in: job)))
        }
        return .errored(log: logs.joined(separator: "\n"))
    }

    /// When the check's job was queued and started, for one that hasn't finished.
    public func times(of check: TerraformPlanCheck) async throws(Failure) -> TerraformRunTimes {
        let job = try await job(linkedBy: check.link, name: check.name)
        guard let queuedAt = job.queuedAt ?? job.startedAt else { throw .failed("CircleCI didn't say when the job started.") }
        return TerraformRunTimes(queuedAt: queuedAt, planningAt: job.startedAt)
    }
}

/// A failed step's log as Terraform prints its errors: each diagnostic's box, from `╷` to `╵`,
/// or the end of the log when it has none.
enum TerraformLog {
    static func errors(in log: String) -> String {
        let lines = log.replacingOccurrences(of: "\r", with: "").split(separator: "\n", omittingEmptySubsequences: false)
        var boxes: [Substring] = []
        var isInBox = false
        for line in lines {
            let plain = line.replacing(/\u{1B}\[[0-9;]*[A-Za-z]/, with: "")
            if plain.hasPrefix("╷") { isInBox = true }
            if isInBox { boxes.append(line) }
            if plain.hasPrefix("╵") { isInBox = false }
        }
        return (boxes.isEmpty ? Array(lines.suffix(tailLength)) : boxes).joined(separator: "\n")
    }

    /// How much of a log without Terraform's errors to show: enough to see why it stopped.
    private static let tailLength = 40
}
