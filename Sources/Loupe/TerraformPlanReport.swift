import Foundation
import LoupeCore
import LoupeInbox
import LoupeModel

/// `Loupe --terraform-plan <log file | job URL>`: a plan as the Terraform pane reads it, printed
/// with every resource expanded, from a log of `terraform plan` or a CircleCI job's, read with
/// GETs only and the `circleci` CLI's token as the pane does. Opens no windows.
enum TerraformPlanReport {
    static func run(_ source: String) async -> Int32 {
        let plan: TerraformPlan
        do {
            if let link = CircleCIJobLink(url: source), let url = URL(string: source) {
                let check = TerraformPlanCheck(name: "", link: link, url: url, state: .planning)
                switch try await CircleCIJobs.live().plan(of: check) {
                case let .planned(planned): plan = planned
                case let .errored(log):
                    print(log)
                    return 1
                case let .unfinished(status):
                    FileHandle.standardError.write(Data("The job hasn't finished: \(status)\n".utf8))
                    return 1
                }
            } else {
                guard let read = TerraformPlan(log: try String(contentsOf: URL(filePath: source), encoding: .utf8)) else {
                    FileHandle.standardError.write(Data("The log has no Terraform plan in it.\n".utf8))
                    return 1
                }
                plan = read
            }
        } catch {
            FileHandle.standardError.write(Data("Couldn't read the plan: \(error)\n".utf8))
            return 1
        }
        let outline = TerraformPlanOutline(plan)
        print(outline.fullText, terminator: "")
        let actions = Dictionary(grouping: outline.resources, by: { "\($0.action)" }).map { "\($0.value.count) \($0.key)" }.sorted()
        FileHandle.standardError.write(Data("\(outline.resources.count) rows: \(actions.joined(separator: ", "))\n".utf8))
        return 0
    }
}
