import Foundation
import LoupeModel

/// A plan's lines as `terraform plan` prints them, split into runs by what each piece is, for
/// `TerraformPlanOutline` to colour by kind: each resource's row saying what will happen to it,
/// its block, and the "Plan:" line and outputs that follow.
enum TerraformPlanText {
    /// The row for a resource: its symbol and address and what will happen to it, in the
    /// action's colour, then why, and what forces a replacement.
    static func row(_ resource: TerraformPlan.Resource) -> [[Run]] {
        var first = symbol(resource.symbol, action: resource.action) + [Run(" "), Run(resource.address, .address), Run(" ")]
        if resource.phrase.hasPrefix("has moved to ") {
            first += [Run("has moved to ", .action(.none)), Run(String(resource.phrase.dropFirst("has moved to ".count)), .address)]
        } else {
            first.append(Run(resource.phrase, .action(resource.action)))
        }
        var lines = [first]
        lines += resource.reasons.map { [Run("    "), Run($0, .comment)] }
        if !resource.forcing.isEmpty {
            lines.append([Run("    "), Run("# forces replacement: " + resource.forcing.joined(separator: ", "), .forcesReplacement)])
        }
        return lines
    }

    /// The resource's block, as printed.
    static func block(_ resource: TerraformPlan.Resource) -> [[Run]] {
        resource.block.map(highlighted)
    }

    /// What follows the resources: the "Plan:" line and the outputs' changes, or that there's
    /// nothing to do.
    static func trailer(_ plan: TerraformPlan) -> [[Run]] {
        if plan.resources.isEmpty && plan.outputs.isEmpty {
            return [[Run("No changes.", .noChanges), Run(" Your infrastructure matches the configuration.", .heading)]]
        }
        var lines: [[Run]] = []
        if !plan.resources.isEmpty {
            lines.append([Run("Plan:", .heading), Run(" " + plan.counts.summary + ".")])
        }
        if !plan.outputs.isEmpty {
            if !plan.resources.isEmpty { lines.append([]) }
            lines.append([Run("Changes to Outputs:", .heading)])
            lines += plan.outputs.map(highlighted)
        }
        return lines
    }

    /// A line of a block split by kind: its change's symbol, names, values, placeholders for
    /// what isn't known or shown, arrows and comments.
    static func highlighted(_ line: String) -> [Run] {
        var runs: [Run] = []
        func add(_ text: Substring, _ role: Run.Role = .plain) {
            if role == .plain, let last = runs.last, last.role == .plain {
                runs[runs.count - 1].text += text
            } else {
                runs.append(Run(String(text), role))
            }
        }
        var rest = Substring(line)
        let indent = rest.prefix { $0 == " " }
        add(indent)
        rest = rest.dropFirst(indent.count)
        if let symbol = symbols.first(where: { rest.hasPrefix($0 + " ") || rest == $0 }) {
            runs += self.symbol(symbol)
            rest = rest.dropFirst(symbol.count)
        }
        var isFirstWord = true
        while let character = rest.first {
            if character == "#" {
                add(rest, rest.contains("forces replacement") ? .forcesReplacement : .comment)
                break
            } else if character == "\"" {
                let string = quoted(rest)
                add(string, .string)
                rest = rest.dropFirst(string.count)
            } else if let arrow = ["  -> ", " -> ", "->"].first(where: { rest.hasPrefix($0) }) {
                add(rest.prefix(arrow.count), .arrow)
                rest = rest.dropFirst(arrow.count)
            } else if let placeholder = placeholders.first(where: { rest.hasPrefix($0) }) {
                add(rest.prefix(placeholder.count), .placeholder)
                rest = rest.dropFirst(placeholder.count)
            } else if character.isLetter || character == "_" {
                let word = rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
                let after = rest.dropFirst(word.count)
                let role: Run.Role = if ["true", "false", "null"].contains(word) {
                    .constant
                } else if after.hasPrefix("(") {
                    .function
                } else if isFirstWord && ["resource", "data"].contains(word) {
                    .keyword
                } else if isFirstWord && after.drop(while: { $0 == " " }).first == "=" {
                    .attribute
                } else {
                    .plain
                }
                add(word, role)
                rest = after
                isFirstWord = false
            } else if character.isNumber {
                let number = rest.prefix { $0.isNumber || $0 == "." }
                add(number, .constant)
                rest = rest.dropFirst(number.count)
                isFirstWord = false
            } else {
                add(rest.prefix(1))
                rest = rest.dropFirst()
                if character != " " { isFirstWord = false }
            }
        }
        return runs
    }

    /// The CLI's symbol for a change, padded on the left to line up, each part in its colour.
    private static func symbol(_ symbol: String, action: TerraformPlan.Action? = nil) -> [Run] {
        let runs: [Run] = switch symbol {
        case "+": [Run("+", .symbol(.create))]
        case "-": [Run("-", .symbol(.delete))]
        case "~": [Run("~", .symbol(.update))]
        case "<=": [Run("<=", .symbol(.read))]
        case ".": [Run(".", .symbol(.forget))]
        case "-/+": [Run("-", .symbol(.delete)), Run("/"), Run("+", .symbol(.create))]
        case "+/-": [Run("+", .symbol(.create)), Run("/"), Run("-", .symbol(.delete))]
        case "+/.": [Run("+", .symbol(.create)), Run("/"), Run(".", .symbol(.forget))]
        default: []
        }
        guard action != nil else { return runs }
        return [Run(String(repeating: " ", count: max(0, 3 - symbol.count)))] + runs
    }

    private static let symbols = ["-/+", "+/-", "+/.", "<=", "+", "-", "~", "."]
    private static let placeholders = ["(known after apply)", "(sensitive value)", "(sensitive)", "(write-only attribute)"]
}

/// A piece of the plan's text and what it is, which says how it's coloured.
struct Run {
    enum Role: Equatable {
        case plain, heading, noChanges, address, comment, forcesReplacement, unchanged
        case attribute, string, constant, placeholder, arrow, keyword, function
        /// The words saying what will happen to a resource.
        case action(TerraformPlanOutline.Action)
        case symbol(TerraformPlanOutline.Action)
    }

    var text: String
    var role: Role

    init(_ text: String, _ role: Role = .plain) {
        self.text = text
        self.role = role
    }
}

/// The string `text` starts with, quotes and all, or the rest of the line if it's never closed.
private func quoted(_ text: Substring) -> Substring {
    var index = text.index(after: text.startIndex)
    while index < text.endIndex {
        if text[index] == "\\" {
            index = text.index(index, offsetBy: 2, limitedBy: text.endIndex) ?? text.endIndex
            continue
        }
        if text[index] == "\"" { return text[...index] }
        index = text.index(after: index)
    }
    return text
}
