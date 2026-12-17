import AppKit
import LoupeCore
import LoupeInbox
import LoupeModel
import SwiftUI

/// The sidebar's row for the PR's Terraform plans, under Conversation, while its checks report
/// any: what the plans add, destroy and change, summed, and across how many root modules
/// ("envs").
struct TerraformRow: View {
    @Bindable var tab: PullRequestTab
    @State private var isHovered = false

    static let symbol = "square.stack.3d.up"

    var body: some View {
        let isShown = tab.shownSection == .terraform
        let summary = TerraformPages.plans(for: tab).summary(of: tab.terraformPlans)
        Button { tab.showTerraform() } label: {
            VStack(alignment: .leading, spacing: 2) {
                Label("Terraform", systemImage: Self.symbol)
                Label {
                    HStack(spacing: 4) {
                        SummaryText(summary: summary, isOnAccent: isShown)
                        if tab.areTerraformPlansStale {
                            Text(verbatim: "· earlier commit")
                                .foregroundStyle(isShown ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary))
                        }
                    }
                    .font(.caption)
                    .lineLimit(1)
                } icon: {
                    // Lines the summary up under the title.
                    Image(systemName: Self.symbol).hidden()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text(verbatim: "Show the Terraform plans (⌃5)"))
        .accessibilityAddTraits(isShown ? .isSelected : [])
        .accessibilityIdentifier("terraform-row")
        .foregroundStyle(isShown ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(sidebarRowStyle(isShown: isShown, isHovered: isHovered), in: RoundedRectangle(cornerRadius: 5))
        .onHover { isHovered = $0 }
        // Sits right under the Conversation row, whose own padding spaces them.
        .padding([.horizontal, .bottom], 8)
    }
}

/// "+8 -2 ~1 across 2 envs", then any still planning or failed.
private struct SummaryText: View {
    let summary: TerraformPlansSummary
    let isOnAccent: Bool

    var body: some View {
        let secondary = isOnAccent ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary)
        HStack(spacing: 4) {
            if summary.planned > 0 {
                CountsText(counts: summary.counts, isOnAccent: isOnAccent)
                Text(verbatim: "across \(summary.planned) \(summary.planned == 1 ? "env" : "envs")")
                    .foregroundStyle(secondary)
            }
            if summary.planning > 0 {
                Text(verbatim: "\(summary.planned > 0 ? "· " : "")\(summary.planning) planning")
                    .foregroundStyle(secondary)
            }
            if summary.failed > 0 {
                Text(verbatim: "\(summary.planned + summary.planning > 0 ? "· " : "")\(summary.failed) failed")
                    .foregroundStyle(isOnAccent ? AnyShapeStyle(.white) : AnyShapeStyle(.diffDanger))
            }
        }
    }
}

/// "+8 -2 ~1": to add, to destroy, to change, coloured as Terraform colours them.
private struct CountsText: View {
    let counts: TerraformPlanCounts
    let isOnAccent: Bool

    var body: some View {
        HStack(spacing: 4) {
            count("+", counts.add, .diffSuccess)
            count("-", counts.destroy, .diffDanger)
            count("~", counts.change, .diffAttention)
        }
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "+\(counts.add) -\(counts.destroy) ~\(counts.change)"))
    }

    private func count(_ symbol: String, _ number: Int, _ color: Color) -> some View {
        Text(verbatim: "\(symbol)\(number)")
            .foregroundStyle(isOnAccent ? AnyShapeStyle(.white) : number == 0 ? AnyShapeStyle(.secondary) : AnyShapeStyle(color))
    }
}

/// The PR's Terraform plans beside the sidebar: the envs CI planned, each with its counts, and
/// the chosen one's plan as Terraform prints it. The plans are read by the PR's view, in the
/// background, each shown here as it arrives.
struct TerraformPane: View {
    @Bindable var plans: TerraformPlans
    let checks: [TerraformPlanCheck]
    /// The plans are an earlier head commit's, as the head's are yet to start.
    let isStale: Bool

    var body: some View {
        VStack(spacing: 0) {
            bar
            Divider()
            HStack(spacing: 0) {
                envList
                    .frame(width: 260)
                Divider()
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("terraform-pane")
    }

    private var bar: some View {
        HStack(spacing: 8) {
            Image(systemName: TerraformRow.symbol)
                .foregroundStyle(.secondary)
            Text("Terraform")
                .font(.headline)
            SummaryText(summary: plans.summary(of: checks), isOnAccent: false)
                .lineLimit(1)
            if isStale {
                Label("Earlier commit's plans", systemImage: "clock.arrow.circlepath")
                    .foregroundStyle(.diffAttention)
                    .lineLimit(1)
                    .help("These plans are for a commit since pushed over; the latest commit's plan jobs haven't started yet")
                    .accessibilityIdentifier("terraform-stale")
            }
            Spacer(minLength: 8)
            if let check = plans.selected {
                Button("Open in CircleCI", systemImage: "safari") { openInBrowser(check.url) }
                    .labelStyle(.iconOnly)
                    .help("Open the plan's job in CircleCI in the default browser")
            }
        }
        .font(.callout)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private var envList: some View {
        List(selection: Binding(get: { plans.selectedId }, set: { id in Task { await plans.select(id) } })) {
            ForEach(plans.listed(checks)) { check in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: check.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    EnvState(check: check, counts: plans.counts(of: check), isUnread: plans.couldntRead(check))
                        .font(.caption)
                }
                .padding(.vertical, 2)
                .help(Text(verbatim: check.name))
                .tag(check.id)
            }
        }
        .accessibilityIdentifier("terraform-envs")
    }

    @ViewBuilder
    private var detail: some View {
        if let check = plans.selected {
            PlanView(plans: plans, check: check)
                .id(check.url)
        } else {
            ContentUnavailableView {
                Label("Choose an environment", systemImage: TerraformRow.symbol)
            } description: {
                Text("Its plan shows here, as Terraform prints it.")
            }
        }
    }
}

/// What an env's check, or its plan once read, says of it, under its name in the list.
private struct EnvState: View {
    let check: TerraformPlanCheck
    let counts: TerraformPlanCounts?
    /// Its plan couldn't be read from CircleCI.
    let isUnread: Bool

    var body: some View {
        switch check.state {
        case .planned where isUnread:
            Text("Couldn't read the plan").foregroundStyle(.diffDanger)
        case .planned:
            if let counts, counts.hasChanges {
                CountsText(counts: counts, isOnAccent: false)
            } else {
                Text(counts == nil ? "Planned" : "No changes").foregroundStyle(.secondary)
            }
        case .planning:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text("Planning…")
            }
            .foregroundStyle(.secondary)
        case let .failed(description):
            Text(verbatim: description ?? "Failed")
                .foregroundStyle(.diffDanger)
                .lineLimit(1)
        }
    }
}

/// The chosen env's plan: a line saying what it comes to, over the plan as Terraform prints it.
private struct PlanView: View {
    let plans: TerraformPlans
    let check: TerraformPlanCheck

    var body: some View {
        if check.state == .planning {
            ContentUnavailableView {
                Label("Still planning", systemImage: "clock")
            } description: {
                VStack(spacing: 4) {
                    if let times = plans.times(of: check) {
                        EveryMinute { now in
                            Text(verbatim: "\(times.summary(now: now)).")
                        }
                    }
                    Text(verbatim: "\(check.name)'s plan shows here once its job has finished.")
                }
            } actions: {
                Button("Open in CircleCI") { openInBrowser(check.url) }
            }
        } else {
            switch plans.plan(of: check) {
            case .loading, nil:
                LoadingLabel(title: "Reading the plan from CircleCI…")
            case let .failed(failure):
                ContentUnavailableView {
                    Label(failure.title, systemImage: "exclamationmark.triangle")
                } description: {
                    Text(LocalizedStringKey(failure.message)).textSelection(.enabled)
                } actions: {
                    Button("Try Again") { Task { await plans.retry() } }
                }
            case let .loaded(.planned(plan)):
                VStack(spacing: 0) {
                    header(Text(verbatim: plan.resources.isEmpty && plan.outputs.isEmpty ? "No changes." : "Plan: \(plan.counts.summary)."), expandsAll: !plan.resources.isEmpty)
                    Divider()
                    if let outline = plans.outline(of: check) {
                        PlanOutlineView(plans: plans, check: check, outline: outline, expanded: plans.expanded(in: check), current: plans.current(in: check))
                            .accessibilityIdentifier("terraform-plan")
                    }
                }
            case let .loaded(.errored(log)):
                VStack(spacing: 0) {
                    header(Text("The plan errored").foregroundStyle(.diffDanger))
                    Divider()
                    TerminalTextView(text: log.isEmpty ? "CircleCI kept no log of the error." : log, identity: check.url.absoluteString, scrollsToEnd: false)
                        .accessibilityIdentifier("terraform-plan")
                }
            case let .loaded(.unfinished(status)):
                ContentUnavailableView {
                    Label("No plan to show", systemImage: "questionmark.circle")
                } description: {
                    Text(verbatim: "CircleCI says the job is \(status.replacingOccurrences(of: "_", with: " ")).")
                } actions: {
                    Button("Open in CircleCI") { openInBrowser(check.url) }
                }
            }
        }
    }

    private func header(_ summary: Text, expandsAll: Bool = false) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: check.name).font(.headline).lineLimit(1)
            summary.foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
            if plans.isRefreshing(check) {
                ProgressView().controlSize(.small)
            } else {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await plans.refresh(check) } }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Read the plan again from CircleCI (⌘R)")
                    .accessibilityIdentifier("terraform-refresh")
            }
            if expandsAll {
                let isAllExpanded = plans.isAllExpanded(in: check)
                Button { plans.setAllExpanded(!isAllExpanded, in: check) } label: {
                    Text(isAllExpanded ? "Collapse All" : "Expand All")
                        .font(.callout)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(.quaternary))
                        .contentShape(Capsule())
                }
                .buttonStyle(.borderless)
                .help(isAllExpanded ? "Collapse every resource (⌥⌘←)" : "Expand every resource to show its changes (⌥⌘→)")
                .accessibilityIdentifier("terraform-expand-all")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        // The plan's text view leaves the I-beam set when the pointer moves up out of it, and
        // nothing here would set it back.
        .onContinuousHover { phase in
            if case .active = phase { NSCursor.arrow.set() }
        }
    }
}

/// Each tab's Terraform plans, made when first shown and kept while the tab lives, read with
/// the CircleCI pane's client.
@MainActor
enum TerraformPages {
    private static let pages = NSMapTable<PullRequestTab, TerraformPlans>.weakToStrongObjects()

    static func plans(for tab: PullRequestTab) -> TerraformPlans {
        if let plans = pages.object(forKey: tab) { return plans }
        let plans = TerraformPlans(client: CircleCIPages.client)
        pages.setObject(plans, forKey: tab)
        return plans
    }

    static func existingPlans(for tab: PullRequestTab) -> TerraformPlans? {
        pages.object(forKey: tab)
    }
}
