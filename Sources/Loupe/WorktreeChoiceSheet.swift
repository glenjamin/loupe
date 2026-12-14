import LoupeGit
import LoupeInbox
import SwiftUI

/// Asks what to do when the PR's branch is checked out in another worktree: open that worktree,
/// or remove it and check the branch out in the checkout. Shows each one's branch and state, as
/// moving the branch needs both clean.
struct WorktreeChoiceSheet: View {
    let choice: WorktreeChoice
    let tab: PullRequestTab

    var body: some View {
        let editor = Editor(for: choice.worktree.directory).name
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "\(choice.worktree.branch ?? tab.pullRequest.headRefName) is checked out in another worktree")
                .font(.headline)
            Text(verbatim: "git checks a branch out in only one place at a time.")
                .foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    Text(verbatim: "")
                    Text(verbatim: "Folder").foregroundStyle(.secondary)
                    Text(verbatim: "Branch").foregroundStyle(.secondary)
                    Text(verbatim: "State").foregroundStyle(.secondary)
                }
                .font(.caption)
                row("Worktree", directory: choice.worktree.directory, branch: choice.worktree.branch, state: choice.worktreeStatus.map(state) ?? ("Folder missing", false))
                row("Checkout", directory: choice.checkout.directory, branch: choice.checkout.branch, state: state(choice.checkout))
            }
            Text(verbatim: choice.canMoveToCheckout
                ? "Removing the worktree deletes its folder, ignored files included. The branch and its commits are kept."
                : "To move the branch to the checkout, first commit or stash its uncommitted changes.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { tab.editorLaunch.worktreeChoice = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Remove Worktree and Use Checkout") {
                    Task { await tab.moveBranchToCheckout { editor, directory in try await open(directory, in: editor) } }
                }
                .disabled(!choice.canMoveToCheckout)
                Button(String("Open Worktree in \(editor)")) {
                    Task { await tab.openWorktree { editor, directory in try await open(directory, in: editor) } }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!choice.canOpenWorktree)
            }
        }
        .padding(20)
        .frame(minWidth: 520)
    }

    private func row(_ label: String, directory: URL, branch: String?, state: (text: String, isClean: Bool)) -> some View {
        GridRow {
            Text(verbatim: label).bold()
            Text(verbatim: tildePath(directory)).textSelection(.enabled)
            Text(verbatim: branch ?? "detached HEAD").fontDesign(.monospaced)
            Label {
                Text(verbatim: state.text)
            } icon: {
                Image(systemName: state.isClean ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(state.isClean ? .green : .orange)
            }
        }
    }
}

/// A checkout's state in a word or two.
private func state(_ status: WorkingTreeState) -> (text: String, isClean: Bool) {
    switch status.problem {
    case nil: ("Clean", true)
    case .uncommittedChanges: ("Uncommitted changes", false)
    case let .operationInProgress(operation, _): ("\(operation.prefix(1).uppercased())\(operation.dropFirst()) under way", false)
    case .notOnRemote: ("Clean", true)
    }
}
