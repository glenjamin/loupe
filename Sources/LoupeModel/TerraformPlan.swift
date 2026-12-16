import Foundation

/// What a plan would do, read from the log of the CI job that ran `terraform plan`: each
/// resource's change as the CLI prints it, then the "Plan:" line's counts and the outputs'
/// changes. Only what follows "Terraform will perform the following actions:" is read, so
/// refreshing and changes made outside Terraform are left out.
public struct TerraformPlan: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        case none, create, delete, update, replace, read
        /// No longer managed, but left alone rather than destroyed.
        case forget
    }

    public struct Resource: Sendable, Equatable {
        /// The address, with the deposed object's key for a deposed one; the new address for one
        /// that moved.
        public var id: String
        /// The address the CLI's comment starts with: the old one for one that moved.
        public var address: String
        /// What the comment says will happen, after the address: "will be created".
        public var phrase: String
        public var action: Action
        /// The CLI's symbol before its block, such as "+" or "-/+"; empty when it has none, as
        /// for a move alone.
        public var symbol: String
        /// The comments under the first saying why: "(because … is not in configuration)".
        public var reasons: [String]
        /// The attributes whose change forces a replacement, as the block names them.
        public var forcing: [String]
        /// The block as printed, `resource "type" "name" {` to `}`, each line indented as printed.
        public var block: [String]

        public init(id: String, address: String, phrase: String, action: Action, symbol: String, reasons: [String] = [], forcing: [String] = [], block: [String] = []) {
            self.id = id
            self.address = address
            self.phrase = phrase
            self.action = action
            self.symbol = symbol
            self.reasons = reasons
            self.forcing = forcing
            self.block = block
        }
    }

    public var resources: [Resource]
    /// The "Plan:" line's, or counted from the resources when it has none.
    public var counts: TerraformPlanCounts
    /// The lines under "Changes to Outputs:", as printed.
    public var outputs: [String]

    public init(resources: [Resource], counts: TerraformPlanCounts? = nil, outputs: [String] = []) {
        self.resources = resources
        self.counts = counts ?? resources.reduce(.zero) { counts, resource in
            var counts = counts
            switch resource.action {
            case .create: counts.add += 1
            case .delete: counts.destroy += 1
            case .update: counts.change += 1
            case .replace: counts.add += 1; counts.destroy += 1
            case .none, .read, .forget: break
            }
            return counts
        }
        self.outputs = outputs
    }

    /// Reads the last plan printed in `log`, with or without the CLI's colours; nil when it
    /// holds none.
    public init?(log: String) {
        let lines = log.replacingOccurrences(of: "\r", with: "").replacing(/\u{1B}\[[0-9;]*[A-Za-z]/, with: "")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let actions = lines.lastIndex { $0.trimmingCharacters(in: .whitespaces) == "Terraform will perform the following actions:" }
        let outputsOnly = lines.lastIndex { $0.hasPrefix("Changes to Outputs:") }
        guard let start = actions.map({ $0 + 1 }) ?? outputsOnly else {
            guard lines.contains(where: { $0.hasPrefix("No changes.") }) else { return nil }
            self.init(resources: [])
            return
        }
        var resources: [Resource] = []
        var counts: TerraformPlanCounts?
        var outputs: [String] = []
        var index = start
        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix("Plan:") {
                counts = TerraformPlanCounts(checkDescription: line)
            } else if line.hasPrefix("Changes to Outputs:") {
                index += 1
                while index < lines.count, isIndented(lines[index]) {
                    outputs.append(lines[index])
                    index += 1
                }
                break
            } else if isHeader(line) {
                var end = index + 1
                while end < lines.count, !isHeader(lines[end]), isIndented(lines[end]) {
                    end += 1
                }
                resources.append(resource(Array(lines[index..<end])))
                index = end
                continue
            } else if !isIndented(line) {
                // What the CLI prints after the plan, such as where it was saved.
                break
            }
            index += 1
        }
        self.init(resources: resources, counts: counts, outputs: trimmed(outputs))
    }
}

/// `  # <address> will be created`: a resource's first comment, at the CLI's indent for them.
private func isHeader(_ line: String) -> Bool {
    line.hasPrefix("  # ") && !line.hasPrefix("  # (")
}

/// Part of a resource or output: blank, indented, or a replacement's symbol, which the CLI
/// starts in the first column.
private func isIndented(_ line: String) -> Bool {
    line.isEmpty || line.hasPrefix(" ") || ["-/+ ", "+/- ", "+/. "].contains { line.hasPrefix($0) }
}

/// A resource from its comments and block, as printed.
private func resource(_ lines: [String]) -> TerraformPlan.Resource {
    let header = String(lines[0].dropFirst("  # ".count))
    let markers = [" will be ", " must be ", " is tainted", " has moved to ", " will no longer be managed"]
    let split = markers.compactMap { header.range(of: $0) }.min { $0.lowerBound < $1.lowerBound }
    let address = split.map { String(header[..<$0.lowerBound]) } ?? header
    let phrase = split.map { String(header[$0.lowerBound...].dropFirst()) } ?? ""
    let reasons = lines.dropFirst().prefix { $0.hasPrefix("  # (") }.map { String($0.dropFirst("  # ".count)) }
    let block = trimmed(Array(lines.dropFirst(1 + reasons.count)))
    let symbol = block.first.map { $0.trimmingCharacters(in: .whitespaces).prefix { $0 != " " } }.map(String.init) ?? ""
    let isSymbol = ["+", "-", "~", "-/+", "+/-", "<=", ".", "+/."].contains(symbol)
    let moved = phrase.hasPrefix("has moved to ") ? String(phrase.dropFirst("has moved to ".count)) : nil
    let forcing = block.filter { $0.hasSuffix("# forces replacement") }.compactMap { line -> String? in
        let words = line.trimmingCharacters(in: .whitespaces).split(separator: " ")
        let name = words.first.map { ["+", "-", "~"].contains($0) } == true ? words.dropFirst().first : words.first
        return name.map(String.init)
    }
    return TerraformPlan.Resource(id: moved ?? address, address: address, phrase: phrase, action: action(phrase), symbol: isSymbol ? symbol : "", reasons: reasons, forcing: forcing, block: block)
}

/// What the CLI's words for a resource say will happen to it.
private func action(_ phrase: String) -> TerraformPlan.Action {
    if phrase.contains("will not be destroyed") && !phrase.contains("replaced") { return .forget }
    if phrase.contains("replaced") { return .replace }
    if phrase.contains("destroyed") { return .delete }
    if phrase.contains("created") { return .create }
    if phrase.contains("updated in-place") { return .update }
    if phrase.contains("read during apply") { return .read }
    return .none
}

/// Without the blank lines at either end.
private func trimmed(_ lines: [String]) -> [String] {
    Array(lines.drop { $0.trimmingCharacters(in: .whitespaces).isEmpty }.reversed().drop { $0.trimmingCharacters(in: .whitespaces).isEmpty }.reversed())
}
