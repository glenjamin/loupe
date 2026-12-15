import LoupeInbox
import LoupeModel
import SwiftUI

/// The PR's stack across the header, bottom first as GitHub's stack map reads up from the
/// base: `gazette #277 → #278 → #281`, each with its review glyph. This PR is in bold; clicking
/// any other opens it, or shows its tab. A stack that forks has a row for each further branch,
/// starting under the PR it forks from: `↳ #279`.
struct StackBar: View {
    let line: StackLine
    let tab: PullRequestTab

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(line.branches.enumerated()), id: \.offset) { index, branch in
                row(branch, sharing: line.sharedLength(of: index))
            }
        }
    }

    /// A branch, its first `shared` PRs left as space as the rows above show them.
    private func row(_ branch: [PullRequestSummary], sharing shared: Int) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "square.stack.3d.up")
                .help("Stacked pull requests, from the bottom up")
                .opacity(shared == 0 ? 1 : 0)
                .accessibilityHidden(shared > 0)
            ForEach(Array(branch.enumerated()), id: \.element.id) { index, pullRequest in
                if index > 0 {
                    Image(systemName: index == shared ? "arrow.turn.down.right" : "arrow.right")
                        .imageScale(.small)
                        .foregroundStyle(.tertiary)
                        .opacity(index < shared ? 0 : 1)
                        .accessibilityHidden(index < shared)
                }
                if index < shared {
                    label(pullRequest, named: index == 0).hidden()
                } else {
                    entry(pullRequest, named: index == 0)
                }
            }
        }
    }

    @ViewBuilder
    private func entry(_ pullRequest: PullRequestSummary, named: Bool) -> some View {
        if pullRequest.id == line.current {
            label(pullRequest, named: named)
                .fontWeight(.semibold)
                .foregroundStyle(.primary)
                .help("This PR: \(pullRequest.title)")
        } else {
            Button {
                Task { await tab.open(PullRequestLink(repository: pullRequest.repository, number: pullRequest.number)) }
            } label: {
                label(pullRequest, named: named).contentShape(Rectangle())
            }
            .background(StackEntryMarker())
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            .help("Open \(repositoryName(pullRequest)) #\(pullRequest.number): \(pullRequest.title) (\(StackReviewGlyph.words(pullRequest)))")
        }
    }

    private func label(_ pullRequest: PullRequestSummary, named: Bool) -> some View {
        HStack(spacing: 3) {
            Text(verbatim: named ? "\(repositoryName(pullRequest)) #\(pullRequest.number)" : "#\(pullRequest.number)")
                .monospacedDigit()
            StackReviewGlyph(pullRequest: pullRequest)
        }
    }
}

/// Where a stacked PR's review stands, as a small glyph: merged or closed, a draft, approved,
/// changes requested, or waiting on review.
struct StackReviewGlyph: View {
    let pullRequest: PullRequestSummary

    var body: some View {
        Group {
            if pullRequest.state == .merged {
                Image(systemName: "arrow.triangle.merge").foregroundStyle(.purple)
            } else if pullRequest.state == .closed {
                Image(systemName: "xmark.circle").foregroundStyle(.secondary)
            } else if pullRequest.isDraft {
                Image(systemName: "circle.dashed").foregroundStyle(.secondary)
            } else {
                switch pullRequest.reviewDecision {
                case .approved: Image(systemName: "checkmark.circle.fill").foregroundStyle(.diffSuccess)
                case .changesRequested: Image(systemName: "xmark.circle.fill").foregroundStyle(.diffDanger)
                case .reviewRequired, .unknown, nil: Image(systemName: "circle").foregroundStyle(.diffAttention)
                }
            }
        }
        .imageScale(.small)
    }

    static func words(_ pullRequest: PullRequestSummary) -> String {
        if pullRequest.state == .merged { return "merged" }
        if pullRequest.state == .closed { return "closed" }
        if pullRequest.isDraft { return "draft" }
        return switch pullRequest.reviewDecision {
        case .approved: "approved"
        case .changesRequested: "changes requested"
        case .reviewRequired, .unknown, nil: "awaiting review"
        }
    }
}

/// Beneath the Merge button of a PR stacked on another that's still open: which to merge first.
/// Only a reminder; the button is as GitHub's merge state has it.
struct MergeFirstLabel: View {
    let parent: PullRequestSummary

    var body: some View {
        Label {
            Text(verbatim: "Merge #\(parent.number) first")
        } icon: {
            Image(systemName: "square.stack.3d.up")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize()
        .help("This is stacked on \(repositoryName(parent)) #\(parent.number), \(parent.title), which isn't merged yet")
    }
}

/// Lets the snapshot run find the stack bar's other PRs to click. Clicks pass through it to
/// the button it sits behind.
struct StackEntryMarker: NSViewRepresentable {
    final class Marker: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {}
}
