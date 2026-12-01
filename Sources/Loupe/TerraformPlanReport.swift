import Foundation
import LoupeCore
import LoupeInbox
import LoupeModel

/// `Loupe --terraform-plan <plan.json | run URL>`: a plan as the Terraform pane reads it, printed
/// as `terraform show` would, from a JSON plan (`terraform show -json`) or a Terraform Cloud run,
/// read with GETs only and `terraform login`'s token as the pane does. Opens no windows.
enum TerraformPlanReport {
    static func run(_ source: String) async -> Int32 {
        let plan: TerraformPlan
        do {
            if let link = TerraformRunLink(url: source) {
                let check = TerraformPlanCheck(organization: link.organization, workspace: link.workspace, runId: link.runId, url: link.url, state: .planning)
                switch try await TerraformCloudRuns.live().plan(of: check) {
                case let .planned(planned): plan = planned
                case let .errored(log):
                    print(log)
                    return 1
                case let .unfinished(status):
                    FileHandle.standardError.write(Data("The run hasn't finished planning: \(status)\n".utf8))
                    return 1
                }
            } else {
                plan = try TerraformPlan(json: Data(contentsOf: URL(filePath: source)))
            }
        } catch {
            FileHandle.standardError.write(Data("Couldn't read the plan: \(error)\n".utf8))
            return 1
        }
        let text = TerraformPlanText.render(plan)
        print(isatty(STDOUT_FILENO) != 0 ? text : plain(text), terminator: "")
        let outline = TerraformPlanOutline(plan)
        let actions = Dictionary(grouping: outline.resources, by: { "\($0.action)" }).map { "\($0.value.count) \($0.key)" }.sorted()
        FileHandle.standardError.write(Data("\(outline.resources.count) rows: \(actions.joined(separator: ", "))\n".utf8))
        return 0
    }
}

/// The text without its SGR escapes, for a file or pipe.
private func plain(_ text: String) -> String {
    text.replacing(/\u{1B}\[[0-9;]*m/, with: "")
}
