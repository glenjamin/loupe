import Foundation
import LoupeModel
import Testing

struct TerraformPlanLogTests {
    @Test func readsEachResourceAndWhatFollowsAsTheCLIPrintsThem() throws {
        let plan = try #require(TerraformPlan(log: try fixture("terraform/plan.txt")))

        #expect(plan.resources.map(\.id) == ["terraform_data.dns", "terraform_data.listener[0]", "terraform_data.old_queue[0]", "terraform_data.service"])
        #expect(plan.resources.map(\.action) == [.replace, .create, .delete, .update])
        #expect(plan.resources.map(\.symbol) == ["-/+", "+", "-", "~"])
        #expect(plan.resources[2].reasons == ["(because index [0] is out of range for count)"])
        #expect(plan.resources[0].block.first == "-/+ resource \"terraform_data\" \"dns\" {")
        #expect(plan.resources[0].block.last == "    }")
        #expect(plan.resources[3].block.contains("                exec gazette"), "a heredoc's lines stay as printed")
        #expect(plan.counts == TerraformPlanCounts(add: 2, change: 1, destroy: 2))
        #expect(plan.outputs == ["  ~ endpoint = \"http://gazette:8080\" -> \"grpc://gazette:9090\""])
    }

    @Test func readsTheLastPlanOfAColouredCILogLeavingOutWhatCameBefore() throws {
        let esc = "\u{1B}"
        let log = [
            "\(esc)[0m\(esc)[1maws_s3_bucket.reports: Refreshing state... [id=reports]\(esc)[0m",
            "",
            "\(esc)[1m\(esc)[36mNote:\(esc)[0m\(esc)[1m Objects have changed outside of Terraform\(esc)[0m",
            "",
            "  # aws_s3_bucket.reports has changed",
            "  ~ resource \"aws_s3_bucket\" \"reports\" {",
            "    }",
            "",
            "Terraform will perform the following actions:",
            "",
            "\(esc)[1m  # aws_iam_role.old\(esc)[0m (deposed object 5a1b) will be \(esc)[1m\(esc)[31mdestroyed\(esc)[0m",
            "\(esc)[0m  \(esc)[31m-\(esc)[0m\(esc)[0m resource \"aws_iam_role\" \"old\" {",
            "      \(esc)[31m-\(esc)[0m\(esc)[0m name = \"old\" \(esc)[90m-> null\(esc)[0m\(esc)[0m",
            "    }",
            "",
            "\(esc)[1m  # aws_iam_role.a\(esc)[0m has moved to \(esc)[1maws_iam_role.b\(esc)[0m",
            "    resource \"aws_iam_role\" \"b\" {",
            "        name = \"a\"",
            "    }",
            "",
            "\(esc)[1mPlan:\(esc)[0m 0 to add, 0 to change, 1 to destroy.",
            "\(esc)[90m─────────────────────────────────────────\(esc)[0m",
            "Saved the plan to: plans/tfplan",
        ].joined(separator: "\r\n")
        let plan = try #require(TerraformPlan(log: log))

        #expect(plan.resources.map(\.id) == ["aws_iam_role.old (deposed object 5a1b)", "aws_iam_role.b"])
        #expect(plan.resources.map(\.address) == ["aws_iam_role.old (deposed object 5a1b)", "aws_iam_role.a"])
        #expect(plan.resources.map(\.phrase) == ["will be destroyed", "has moved to aws_iam_role.b"])
        #expect(plan.resources.map(\.action) == [.delete, .none])
        #expect(plan.resources[1].symbol == "")
        #expect(plan.resources[0].block == ["  - resource \"aws_iam_role\" \"old\" {", "      - name = \"old\" -> null", "    }"])
        #expect(plan.counts == TerraformPlanCounts(add: 0, change: 0, destroy: 1))
        #expect(plan.outputs.isEmpty)
    }

    @Test func aPlanWithNothingToDoAndALogWithNoPlanAreToldApart() throws {
        let empty = try #require(TerraformPlan(log: "Terraform has been successfully initialized!\n\nNo changes. Your infrastructure matches the configuration.\n"))
        #expect(empty.resources.isEmpty)
        #expect(empty.counts == .zero)
        #expect(TerraformPlan(log: "Cloning into '.'...\n") == nil)

        let outputsOnly = try #require(TerraformPlan(log: "Changes to Outputs:\n  + endpoint = \"grpc://gazette:9090\"\n\nYou can apply this plan to save these new output values.\n"))
        #expect(outputsOnly.resources.isEmpty)
        #expect(outputsOnly.outputs == ["  + endpoint = \"grpc://gazette:9090\""])
    }
}
