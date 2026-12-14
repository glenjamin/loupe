import Foundation
import LoupeGit
import LoupeModel
import Observation

/// Checking an open PR's branch out in its checkout and opening that in an editor: whether it's
/// under way, and what to tell the viewer when it didn't simply work.
@Observable
@MainActor
public final class EditorLaunch {
    public private(set) var isSwitching = false
    /// Shown until dismissed: why the switch or the editor failed, or what was done differently
    /// from what was asked, such as a fork's PR checked out as a local-only branch.
    public var report: EditorLaunchReport?
    /// Asked while the PR's branch is checked out in another worktree, which git won't let the
    /// checkout switch to: whether to open that worktree, or remove it and use the checkout.
    public var worktreeChoice: WorktreeChoice?

    init() {}

    fileprivate func run(_ work: () async throws -> EditorLaunchReport?) async {
        guard !isSwitching else { return }
        isSwitching = true
        defer { isSwitching = false }
        report = nil
        do {
            report = try await work()
        } catch {
            report = EditorLaunchReport(title: "Couldn't check out the branch", message: error.localizedDescription, isFailure: true)
        }
    }
}

public struct EditorLaunchReport: Sendable, Equatable {
    public let title: String
    public let message: String
    public let isFailure: Bool
}

/// The worktree holding a PR's branch, and the checkout the branch would move to.
public struct WorktreeChoice: Sendable, Equatable, Identifiable {
    public let worktree: Worktree
    /// The worktree's state; nil when its folder has gone.
    public let worktreeStatus: WorkingTreeState?
    public let checkout: WorkingTreeState

    public var id: URL { worktree.directory }
    public var canOpenWorktree: Bool { worktreeStatus != nil }
    /// git removes only a clean worktree, and Loupe switches only a clean checkout.
    public var canMoveToCheckout: Bool { worktreeStatus?.isClean != false && checkout.isClean }
}

extension PullRequestTab {
    /// The checkout the diff was made from, which is the one the editor opens; nil until a diff
    /// has resolved one.
    public var editorCheckout: URL? { checkout }

    /// The editor for this PR's checkout, once there is one.
    public var editor: Editor? { checkout.map(Editor.init(for:)) }

    /// Checks the PR's branch out in its checkout, then has `open` open the checkout in its
    /// editor. Refuses a checkout with uncommitted changes, saying so, without touching it. When
    /// another worktree has the branch, asks with `worktreeChoice` instead.
    public func openInEditor(switcher: CheckoutSwitcher = CheckoutSwitcher(), open: @MainActor (Editor, URL) async throws -> Void) async {
        guard let checkout else { return }
        let pullRequest = pullRequest
        let launch = editorLaunch
        await launch.run {
            let names = [pullRequest.headRefName, "pr-\(pullRequest.number)"]
            if let worktree = try await switcher.worktree(holding: names, besides: checkout) {
                let worktreeStatus = worktree.isMissing ? nil : try await switcher.status(of: worktree.directory)
                launch.worktreeChoice = WorktreeChoice(worktree: worktree, worktreeStatus: worktreeStatus, checkout: try await switcher.status(of: checkout))
                return nil
            }
            return try await switchAndOpen(pullRequest, in: checkout, switcher: switcher, open: open)
        }
    }

    /// Opens the worktree `worktreeChoice` offers in its editor, first bringing its branch up to
    /// the PR's head as the checkout's would be, unless it has changes of its own.
    public func openWorktree(switcher: CheckoutSwitcher = CheckoutSwitcher(), open: @MainActor (Editor, URL) async throws -> Void) async {
        guard let choice = editorLaunch.worktreeChoice else { return }
        editorLaunch.worktreeChoice = nil
        let pullRequest = pullRequest
        let directory = choice.worktree.directory
        await editorLaunch.run {
            guard try await switcher.status(of: directory).isClean else {
                let editor = Editor(for: directory)
                do {
                    try await open(editor, directory)
                } catch {
                    return EditorLaunchReport(title: "Couldn't open \(editor.name)", message: "\(directory.path(percentEncoded: false)) wasn't opened, as \(error.localizedDescription)", isFailure: true)
                }
                return EditorLaunchReport(title: "Opened \(directory.lastPathComponent) as it was", message: "It has uncommitted changes, so its branch wasn't brought up to the PR's head.", isFailure: false)
            }
            return try await switchAndOpen(pullRequest, in: directory, switcher: switcher, open: open)
        }
    }

    /// Removes the worktree `worktreeChoice` offers, then checks the branch out in the checkout
    /// and opens that, as when no worktree had it.
    public func moveBranchToCheckout(switcher: CheckoutSwitcher = CheckoutSwitcher(), open: @MainActor (Editor, URL) async throws -> Void) async {
        guard let choice = editorLaunch.worktreeChoice, let checkout else { return }
        editorLaunch.worktreeChoice = nil
        let pullRequest = pullRequest
        await editorLaunch.run {
            try await switcher.ensureClean(checkout)
            try await switcher.removeWorktree(choice.worktree, of: checkout)
            return try await switchAndOpen(pullRequest, in: checkout, switcher: switcher, open: open)
        }
    }
}

/// Checks the PR's branch out in `directory` and has `open` open it in its editor, returning
/// what to tell the viewer, if anything.
@MainActor
private func switchAndOpen(_ pullRequest: PullRequestSummary, in directory: URL, switcher: CheckoutSwitcher, open: @MainActor (Editor, URL) async throws -> Void) async throws -> EditorLaunchReport? {
    let branch = try await switcher.switchTo(pullRequest: pullRequest.number, of: pullRequest.repository, headRefName: pullRequest.headRefName, in: directory)
    let editor = Editor(for: directory)
    do {
        try await open(editor, directory)
    } catch {
        return EditorLaunchReport(title: "Couldn't open \(editor.name)", message: "\(branch.name) is checked out in \(directory.path(percentEncoded: false)), but \(error.localizedDescription)", isFailure: true)
    }
    return report(on: branch, in: directory)
}

/// What to say about a branch that's checked out but not quite as asked; nil when it's
/// simply the PR's branch at its head.
private func report(on branch: SwitchedBranch, in checkout: URL) -> EditorLaunchReport? {
    var notes: [String] = []
    if branch.isFork {
        notes.append("This PR's branch isn't on \(branch.remote), as it's from a fork, so it's checked out as the local branch \(branch.name), which tracks nothing.")
    }
    if !branch.isAtPullRequestHead {
        notes.append("The local branch \(branch.name) has commits the PR doesn't, so it couldn't be fast-forwarded and was left as it was.")
    }
    guard !notes.isEmpty else { return nil }
    return EditorLaunchReport(title: "Checked out \(branch.name) in \(checkout.lastPathComponent)", message: notes.joined(separator: " "), isFailure: false)
}
