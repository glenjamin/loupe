import AppKit
import LoupeCore
import LoupeGit
import LoupeInbox
import LoupeModel
import SwiftUI

/// One PR's tab: its header, then a sidebar of the conversation, commit picker and files beside
/// whichever of them is chosen, the files once their diff is produced from the local checkout.
struct PullRequestView: View {
    @Bindable var tab: PullRequestTab

    var body: some View {
        let pullRequest = tab.shownPullRequest
        VStack(spacing: 0) {
            PullRequestHeader(pullRequest: pullRequest, tab: tab)
            Divider()
            if tab.pendingChange == .newCommits {
                NewCommitsBanner {
                    Task { await tab.reload() }
                } dismiss: {
                    tab.dismissPendingChange()
                }
                Divider()
            }
            HSplitView {
                ReviewSidebar(tab: tab)
                    .frame(minWidth: 200, idealWidth: 300, maxWidth: 500)
                // Each stays once made, so switching keeps each one's place.
                ZStack {
                    let section = tab.shownSection
                    let showsFiles = section == .files
                    let showsConversation = section == .conversation
                    content(pullRequest)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(showsFiles ? 1 : 0)
                        .allowsHitTesting(showsFiles)
                        .accessibilityHidden(!showsFiles)
                    // The description's editor takes the conversation's place while open; the web
                    // view stays behind it, keeping its place.
                    let editor = showsConversation ? tab.descriptionEditor : nil
                    if let page = showsConversation ? ConversationPage.page(for: tab) : ConversationPage.existingPage(for: tab) {
                        ConversationView(page: page, pullRequest: pullRequest, conversation: tab.conversation, error: tab.isFetchingConversation ? nil : tab.conversationError, isShown: showsConversation && editor == nil)
                    }
                    if let editor {
                        DescriptionEditorView(editor: editor, tab: tab)
                    }
                    let showsCircleCI = section == .circleCI
                    if let failures = showsCircleCI ? CircleCIPages.failures(for: tab) : CircleCIPages.existingFailures(for: tab) {
                        KeptPane(isShown: showsCircleCI, content: CircleCIPane(failures: failures, checks: tab.failedCircleCIChecks, isShown: showsCircleCI))
                    }
                    let showsTerraform = section == .terraform
                    if let plans = showsTerraform ? TerraformPages.plans(for: tab) : TerraformPages.existingPlans(for: tab) {
                        KeptPane(isShown: showsTerraform, content: TerraformPane(plans: plans, checks: tab.terraformPlans, isStale: tab.areTerraformPlansStale))
                    }
                    let showsVisualReview = section == .visualReview
                    if let review = tab.visualReview, let page = showsVisualReview ? VisualReviewPage.page(for: tab) : VisualReviewPage.existingPage(for: tab) {
                        VisualReviewPane(page: page, review: review, isShown: showsVisualReview)
                            .opacity(showsVisualReview ? 1 : 0)
                            .allowsHitTesting(showsVisualReview)
                            .accessibilityHidden(!showsVisualReview)
                    }
                }
                .frame(minWidth: 400)
            }
        }
        // Showing the tab produces the diff if it isn't already in memory. New commits after
        // that are offered by the banner rather than replacing what's being read.
        .task { await tab.load() }
        // Terraform Cloud's plans are read as soon as the PR is shown, and again whenever its
        // checks change, as when a plan finishes or after a push, so they're ready when chosen.
        .task(id: tab.terraformPlans) {
            if !tab.terraformPlans.isEmpty { await TerraformPages.plans(for: tab).show(tab.terraformPlans) }
        }
        // Before any comment box opens, so a `:` and name typed as soon as one does is offered.
        .task { await tab.fetchEmojis() }
    }

    @ViewBuilder
    private func content(_ pullRequest: PullRequestSummary) -> some View {
        switch tab.phase {
        case let .producing(step):
            // One view through every step, only its words changing, so it reads as one wait.
            LoadingLabel(title: step.title(of: pullRequest), detail: step.detail(of: pullRequest))
                .animation(.default, value: step)
        case .noCheckout:
            ContentUnavailableView {
                Label("No local checkout of \(pullRequest.repository)", systemImage: "folder.badge.questionmark")
            } description: {
                Text(noCheckoutDescription(pullRequest))
            } actions: {
                NoCheckoutActions(tab: tab)
            }
        case let .ready(diff):
            FileDetail(tab: tab)
                // A new head can change a file under the same path.
                .id(diff.headOid)
                .dimmed(while: tab.isReplacingShownChanges)
        case let .failed(message):
            ContentUnavailableView {
                Label("Couldn't produce the diff", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message).textSelection(.enabled)
            } actions: {
                Button("Try Again") { Task { await tab.retry() } }
            }
        }
    }

    private func noCheckoutDescription(_ pullRequest: PullRequestSummary) -> String {
        if tab.needsCheckoutFolders {
            return "Diffs come from a local checkout. Choose the folders your checkouts are in, and Loupe will look there for one named \(repositoryName(pullRequest)), or locate one elsewhere."
        }
        let searched = "Diffs come from a local checkout. None was found named \(repositoryName(pullRequest)) under \(tab.checkoutSearchRoots.map { tildePath($0) }.formatted())."
        guard let destination = tab.cloneDestination else { return searched }
        return "\(searched) Clone it into \(tildePath(destination)), or locate one elsewhere."
    }
}

/// Where a repo with no checkout says so in the sidebar, in the commit picker's place, so it
/// shows beside the conversation too, with the ways to get one.
struct NoCheckoutRow: View {
    let tab: PullRequestTab

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("No local checkout", systemImage: "folder.badge.questionmark")
                .foregroundStyle(.secondary)
                .help("Diffs and commits come from a local checkout of \(tab.pullRequest.repository), and none was found")
            NoCheckoutActions(tab: tab, isCompact: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }
}

/// Where the commit picker and files would be, why the diff couldn't be produced, as the
/// conversation can cover the pane that says so.
struct DiffFailedRow: View {
    let tab: PullRequestTab
    let message: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Couldn't produce the diff", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(6)
                .textSelection(.enabled)
            Button("Try Again") { Task { await tab.retry() } }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }
}

/// The ways to get a checkout of a repo that has none: cloning it, the prominent choice where
/// there's somewhere to clone it, or locating one by hand. A clone underway shows git's progress
/// and can be cancelled; one that failed says why.
struct NoCheckoutActions: View {
    let tab: PullRequestTab
    var isCompact = false

    var body: some View {
        let alignment: HorizontalAlignment = isCompact ? .leading : .center
        VStack(alignment: alignment, spacing: 6) {
            switch tab.checkoutClone {
            case let .cloning(progress)?:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: "Cloning \(repositoryName(tab.pullRequest))…")
                        .foregroundStyle(.secondary)
                }
                if let progress {
                    Text(verbatim: progress)
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Button("Cancel") { tab.cancelClone() }
                    .controlSize(isCompact ? .small : .regular)
            case let .failed(message)?:
                Text(verbatim: message)
                    .font(isCompact ? .caption : .body)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(isCompact ? .leading : .center)
                    .textSelection(.enabled)
                buttons
            case nil:
                buttons
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            if tab.needsCheckoutFolders {
                Button(isCompact ? "Choose Folders…" : "Choose Checkout Folders…") {
                    chooseCheckoutFolders(startingAt: nil) { try await tab.chooseCheckoutFolders($0) }
                }
                .buttonStyle(.borderedProminent)
                .help("Choose the folders your checkouts are in")
            }
            if let destination = tab.cloneDestination {
                Button(isCompact ? "Clone" : "Clone Repository") {
                    Task { await tab.cloneCheckout() }
                }
                .buttonStyle(.borderedProminent)
                .help("Clone \(tab.pullRequest.repository) into \(tildePath(destination))")
            }
            Button(isCompact ? "Locate…" : "Locate Checkout…") {
                locateCheckout(of: tab.pullRequest.repository, startingAt: tab.checkoutSearchRoots.first) { directory in
                    try await tab.locateCheckout(at: directory)
                }
            }
            .help("Choose an existing checkout of \(tab.pullRequest.repository)")
        }
        .controlSize(isCompact ? .small : .regular)
    }
}

/// The PR's navigation: its conversation at the top, with its failed CircleCI jobs, CI's visual
/// review and Terraform Cloud's plans under it when there are any, then once the diff is ready
/// the commit picker and the files of the shown changes.
struct ReviewSidebar: View {
    @Bindable var tab: PullRequestTab

    var body: some View {
        VStack(spacing: 0) {
            ConversationRow(tab: tab)
            if !tab.failedCircleCIChecks.isEmpty {
                CircleCIRow(tab: tab)
            }
            if let review = tab.visualReview {
                VisualReviewRow(tab: tab, review: review)
            }
            if !tab.terraformPlans.isEmpty {
                TerraformRow(tab: tab)
            }
            switch tab.phase {
            case let .ready(diff):
                CommitPicker(tab: tab, commits: diff.commits)
                Divider()
                ReviewFileList(tab: tab, changes: shownChanges, selection: fileSelection)
                    .id(diff.headOid)
                    .dimmed(while: tab.isReplacingShownChanges)
            case let .producing(step):
                // Where the commit picker will be, lined up with its label.
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(step.sidebarTitle)
                        .lineLimit(1)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 5)
                .animation(.default, value: step)
                Spacer(minLength: 0)
            case .noCheckout:
                NoCheckoutRow(tab: tab)
                Spacer(minLength: 0)
            case let .failed(message):
                DiffFailedRow(tab: tab, message: message)
                Spacer(minLength: 0)
            }
        }
    }

    private var shownChanges: ReviewChanges? {
        if case let .ready(changes)? = tab.shownChanges { changes } else { nil }
    }

    /// No file reads as selected while the conversation is shown, and picking one shows the
    /// files; the selected file is kept meanwhile, so going back shows it again.
    private var fileSelection: Binding<FileDiff.ID?> {
        Binding {
            tab.section == .files ? tab.selectedFile : nil
        } set: { file in
            tab.selectedFile = file
            if file != nil { tab.section = .files }
        }
    }
}

/// The sidebar's first row, showing the conversation in place of the diff, highlighted as a
/// selected list row while it's shown. On the viewer's own PRs it then offers to edit the
/// description.
struct ConversationRow: View {
    @Bindable var tab: PullRequestTab
    @State private var isHovered = false

    var body: some View {
        let isShown = tab.shownSection == .conversation
        HStack(spacing: 4) {
            let new = isShown ? 0 : tab.newInConversation
            Button { tab.section = .conversation } label: {
                HStack(spacing: 6) {
                    Label("Conversation", systemImage: "bubble.left.and.bubble.right")
                    if new > 0 {
                        Text(verbatim: "\(new) new")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.accentColor, in: Capsule())
                            .accessibilityIdentifier("conversation-new")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(new > 0 ? "Show the conversation, with \(new) new from others since you last read it (⌃1)" : "Show the conversation (⌃1)")
            .accessibilityAddTraits(isShown ? .isSelected : [])
            .background(ConversationRowMarker())
            if isShown, tab.canEditDescription {
                Button("Edit description", systemImage: "pencil") {
                    Task { await tab.editDescription() }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(tab.descriptionEditor != nil)
                .help("Edit this PR's description, starting from it as it is on GitHub now")
            }
        }
        .foregroundStyle(isShown ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(sidebarRowStyle(isShown: isShown, isHovered: isHovered), in: RoundedRectangle(cornerRadius: 5))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation-row")
        .onHover { isHovered = $0 }
        .padding(8)
    }
}

/// Three sections on one row: the PR's name, state and branches; on the viewer's own PRs, while
/// it's open, a Merge button about 70% across, and on any merged or closed PR when that happened;
/// and their reviewers at the right, with any review of their own pending beneath them. On anyone
/// else's open PR the right holds the viewer's own review, and the middle their standing
/// approval or request for changes, if they've given one.
struct PullRequestHeader: View {
    let pullRequest: PullRequestSummary
    let tab: PullRequestTab

    var body: some View {
        HeaderLayout(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: "\(repositoryName(pullRequest)) #\(pullRequest.number)")
                        .font(.headline.monospacedDigit())
                    StateBadge(pullRequest: pullRequest, showsOpen: true)
                    ConflictsBadge(pullRequest: pullRequest, tab: tab)
                    SelfReviewedBadge(isSelfReviewed: tab.isSelfReviewed)
                    if let review = tab.visualReview {
                        VisualReviewBadge(tab: tab, review: review)
                    }
                    PullRequestTitle(title: pullRequest.title, tab: tab)
                }
                HStack(spacing: 10) {
                    if let author = pullRequest.author {
                        Label(author, systemImage: "person")
                    }
                    HStack(spacing: 4) {
                        CopyBranchButton(branch: pullRequest.headRefName)
                        Text(verbatim: "→ \(pullRequest.baseRefName)")
                            .textSelection(.enabled)
                    }
                    .font(.caption.monospaced())
                    OpenInEditorButton(pullRequest: pullRequest, tab: tab)
                    if !tab.deployments.isEmpty {
                        DeploymentButton(deployments: tab.deployments)
                    }
                    if let checks = pullRequest.checks {
                        ChecksIcon(state: checks, contexts: pullRequest.checkContexts)
                        FailedCheckNames(state: checks, contexts: pullRequest.checkContexts)
                    }
                    ReviewDecisionLabel(decision: pullRequest.reviewDecision, requestedReviewers: pullRequest.requestedReviewers)
                    HStack(spacing: 4) {
                        EveryMinute { now in
                            Text("updated \(pullRequest.updatedAt.ago(now: now))")
                        }
                        DelayedSpinner(isActive: tab.isCheckingGitHub)
                            .help("Checking GitHub for changes…")
                        if let error = tab.checkError {
                            BackgroundErrorLabel(error: error)
                        }
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                if let line = tab.stackLine {
                    StackBar(line: line, tab: tab)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            // Each section is always there, empty when it has nothing, so the layout sees three.
            VStack(spacing: 2) {
                if let readiness = tab.mergeReadiness {
                    MergeBox(tab: tab, readiness: readiness)
                } else if let outcome = PullRequestOutcome(pullRequest) {
                    OutcomeLabel(outcome: outcome)
                    if let checks = pullRequest.mergeCommitChecks {
                        MergeCommitChecks(state: checks, contexts: pullRequest.mergeCommitCheckContexts, base: pullRequest.baseRefName)
                    }
                } else if tab.canReview, let verdict = tab.viewerVerdict {
                    ViewerVerdictLabel(verdict: verdict)
                    if let readiness = tab.approvedMergeReadiness {
                        MergeLink(tab: tab, readiness: readiness)
                    }
                }
                if let error = tab.mergeError {
                    MergeErrorLabel(error: error)
                }
            }
            VStack(alignment: .trailing, spacing: 6) {
                if let reviewers = tab.reviewers {
                    ReviewersBlock(tab: tab, reviewers: reviewers)
                }
                // Under the reviewers rather than beside Merge, so neither moves.
                if tab.showsReviewControls {
                    ReviewControls(tab: tab)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

/// The PR's title. On the viewer's own PRs a pencil beside it turns it into a field to rename
/// the PR: Return sends the new title, Escape or leaving the field puts the old one back.
struct PullRequestTitle: View {
    let title: String
    let tab: PullRequestTab
    @State private var draft: String?
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if let draft {
                TextField("Title", text: Binding { draft } set: { self.draft = $0 })
                    .font(.title3)
                    .textFieldStyle(.roundedBorder)
                    .focused($isFocused)
                    .onSubmit { Task { await save(draft) } }
                    .onExitCommand { cancel() }
                    .onChange(of: isFocused) { _, focused in
                        if !focused, !tab.isRenaming { cancel() }
                    }
                    // On the next turn, as the field can't take the focus while it's appearing.
                    .onAppear { DispatchQueue.main.async { isFocused = true } }
                    .accessibilityIdentifier("rename-field")
                DelayedSpinner(isActive: tab.isRenaming)
            } else {
                Text(title)
                    .font(.title3)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
                    .help(title)
                if tab.canRename {
                    Button("Rename", systemImage: "pencil") {
                        tab.clearRenameError()
                        draft = title
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Rename this PR")
                }
            }
            if let error = tab.renameError {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.diffDanger)
                    .help(error)
                    .accessibilityLabel(error)
            }
        }
    }

    private func save(_ draft: String) async {
        if await tab.rename(to: draft) { self.draft = nil }
    }

    private func cancel() {
        draft = nil
    }
}

/// The PR's branch name, which a click copies, saying so for a moment.
struct CopyBranchButton: View {
    let branch: String
    @State private var copies = 0
    @State private var isHovered = false

    var body: some View {
        Button {
            copyText(branch)
            copies += 1
        } label: {
            HStack(spacing: 3) {
                Text(verbatim: branch)
                    .underline(isHovered)
                if copies > 0 {
                    Label("Copied", systemImage: "checkmark")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.green)
                        .transition(.opacity)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(Text(verbatim: "Copy \(branch)"))
        .accessibilityIdentifier("copy-branch")
        // Each copy shows the tick afresh, and it fades a moment after the last.
        .task(id: copies) {
            guard copies > 0 else { return }
            try? await Task.sleep(for: .seconds(1.5))
            withAnimation { copies = 0 }
        }
    }
}

/// Checks the PR's branch out in its checkout and opens that in the repo's editor, with a
/// spinner while git works. Success shows nothing more, as the editor coming up says it; a
/// failure, or a branch not checked out quite as asked, says so in an alert.
struct OpenInEditorButton: View {
    let pullRequest: PullRequestSummary
    let tab: PullRequestTab

    var body: some View {
        let launch = tab.editorLaunch
        Button {
            Task { await tab.openInEditor { editor, directory in try await open(directory, in: editor) } }
        } label: {
            HStack(spacing: 3) {
                if launch.isSwitching {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "hammer")
                }
                Text(verbatim: "Open in \(tab.editor?.name ?? "Editor")")
            }
        }
        .buttonStyle(.borderless)
        .disabled(tab.editor == nil || launch.isSwitching)
        .help(help)
        .alert(
            launch.report?.title ?? "",
            isPresented: Binding(get: { launch.report != nil }, set: { if !$0 { launch.report = nil } }),
            presenting: launch.report
        ) { _ in
            Button("OK") {}
        } message: { report in
            Text(report.message)
        }
        .sheet(item: Binding(get: { launch.worktreeChoice }, set: { launch.worktreeChoice = $0 })) { choice in
            WorktreeChoiceSheet(choice: choice, tab: tab)
        }
    }

    private var help: String {
        guard let checkout = tab.editorCheckout, let editor = tab.editor else {
            if case .noCheckout = tab.phase { return "There's no local checkout of \(pullRequest.repository) to open" }
            return "Available once the diff has found the local checkout"
        }
        if tab.editorLaunch.isSwitching { return "Checking out \(pullRequest.headRefName)…" }
        return "Check out \(pullRequest.headRefName) in \(tildePath(checkout)) and open it in \(editor.name)"
    }
}

/// Opens where the PR is deployed in the browser: its one environment's latest deployment, or
/// a menu of each environment's. One of a commit pushed over since says so, as it's not what's
/// being reviewed.
struct DeploymentButton: View {
    let deployments: [(deployment: Deployment, isAtHead: Bool)]

    var body: some View {
        if deployments.count == 1, let only = deployments.first {
            Button { openInBrowser(only.deployment.url) } label: {
                HStack(spacing: 3) {
                    Image(systemName: "globe")
                    Text(verbatim: title(only))
                }
            }
            .buttonStyle(.borderless)
            .help(help(only))
            .accessibilityIdentifier("open-deployment")
        } else {
            Menu {
                ForEach(deployments, id: \.deployment.environment) { item in
                    Button(title(item)) { openInBrowser(item.deployment.url) }
                        .help(help(item))
                }
            } label: {
                Label("Deployments", systemImage: "globe")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Open one of the PR's deployments")
            .accessibilityIdentifier("open-deployment")
        }
    }

    private func title(_ item: (deployment: Deployment, isAtHead: Bool)) -> String {
        "Open \(item.deployment.environment)" + (item.isAtHead ? "" : " (earlier commit)")
    }

    private func help(_ item: (deployment: Deployment, isAtHead: Bool)) -> String {
        let commit = item.isAtHead ? "the head commit" : "\(item.deployment.commitOid.prefix(7)), since pushed over"
        return "Open \(item.deployment.url.absoluteString), deployed \(item.deployment.deployedAt.ago(now: .now)) from \(commit)"
    }
}

/// The failed checks' names beside the header's checks glyph, cut short on one line; the
/// glyph's popover has the full list.
struct FailedCheckNames: View {
    let state: CheckState
    let contexts: [CheckContext]

    var body: some View {
        let names = contexts.failedCheckNames
        if state == .failure || state == .error, !names.isEmpty {
            Text(names.joined(separator: ", "))
                .foregroundStyle(.diffDanger)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(-1)
        }
    }
}

/// Under "Merged": how the checks went on the commit the merge made on the base branch, and
/// which failed, so a merge that broke the base branch shows.
struct MergeCommitChecks: View {
    let state: CheckState
    let contexts: [CheckContext]
    let base: String

    var body: some View {
        HStack(spacing: 4) {
            ChecksIcon(state: state, contexts: contexts)
            Text(verbatim: base)
                .font(.caption.monospaced())
            FailedCheckNames(state: state, contexts: contexts)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .frame(maxWidth: 240)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Checks on \(base): \(contexts.summary ?? state.rawValue.lowercased())")
        .accessibilityIdentifier("merge-commit-checks")
    }
}

/// Says new commits have been pushed since the diff was produced, without disturbing the diff,
/// and offers to reload it.
struct NewCommitsBanner: View {
    let reload: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.triangle.branch")
                .foregroundStyle(Color.accentColor)
            Text("New commits pushed")
            Spacer(minLength: 0)
            Button("Reload", action: reload)
                .controlSize(.small)
            Button("Dismiss", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Dismiss")
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.1))
    }
}

/// The selected file's diff, of the whole PR or one of its commits.
struct FileDetail: View {
    @Bindable var tab: PullRequestTab
    /// Says so for a moment when the last file not viewed is marked viewed.
    @State private var showsAllViewed = false

    var body: some View {
        detail
            .overlay(alignment: .bottom) {
                if showsAllViewed {
                    Label("All files reviewed", systemImage: "checkmark.circle.fill")
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.bottom, 24)
                        .transition(.opacity)
                }
            }
            .onChange(of: tab.allFilesViewed) { _, allViewed in
                withAnimation { showsAllViewed = allViewed }
            }
            .task(id: showsAllViewed) {
                guard showsAllViewed, (try? await Task.sleep(for: .seconds(2))) != nil else { return }
                withAnimation { showsAllViewed = false }
            }
    }

    @ViewBuilder
    private var detail: some View {
        switch tab.shownChanges {
        case .diffing, nil:
            LoadingLabel(title: "Diffing…")
        case let .failed(message):
            ContentUnavailableView {
                Label(failureTitle, systemImage: "exclamationmark.triangle")
            } description: {
                Text(message).textSelection(.enabled)
            } actions: {
                Button("Try Again") { Task { await tab.show(tab.shownChoice) } }
            }
        case let .ready(changes):
            if let file = changes.files.first(where: { $0.id == tab.selectedFile }) {
                diffView(file)
            } else if let file = changes.hidden.first(where: { $0.id == tab.selectedFile }) {
                hiddenFile(file)
                    // Diffed only once shown, as a vendored file can be enormous.
                    .task(id: ShownFile(choice: tab.shownChoice, path: file.path, ignoresWhitespace: tab.shownIgnoresWhitespace)) { await tab.diffHiddenFile(file.path) }
                    .task(id: ShownFile(choice: tab.shownChoice, path: file.path)) { await tab.comparePackageLock(file.path) }
            } else {
                Text(changes.files.isEmpty && changes.hidden.isEmpty ? "No changes to review" : "No file selected")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// A hidden file's diff once made. Until then its diff last made, from other changes, stays
    /// dimmed in the same place, so switching commit doesn't blank it; with none, a spinner.
    @ViewBuilder
    private func hiddenFile(_ file: ChangedFile) -> some View {
        let state = tab.hiddenFileDiff(of: file.path)
        let ready: FileDiff? = if case let .ready(diff)? = state { diff } else { nil }
        if case let .failed(message)? = state {
            ContentUnavailableView {
                Label("Couldn't diff \(file.path)", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message).textSelection(.enabled)
            }
        } else if let diff = ready ?? tab.lastHiddenFileDiff(of: file.path) {
            diffView(diff)
                .dimmed(while: ready == nil)
        } else {
            LoadingLabel(title: "Diffing…", detail: file.path)
        }
    }

    private func diffView(_ file: FileDiff) -> some View {
        let shown = tab.expandedFile(file)
        return DiffView(
            file: shown, onAnchorClick: { anchor in print("clicked \(anchor)") }, isUnseparated: tab.unseparatedPaths.contains(file.path), review: review(of: file), markdown: tab.markdownPreview(of: file),
            packageLock: tab.packageLockPreview(of: file), image: tab.imagePreview(of: file),
            expandable: tab.expandableContext(of: file), onExpand: { expansion in Task { await tab.expandContext(of: file, expansion) } },
            onCollapse: tab.hasRevealedContext(of: file) ? { tab.collapseContext(of: file) } : nil,
            blocks: tab.threads(on: shown).map { threadBlocks(for: $0, onFileAt: file.path, in: tab) } ?? [],
            commentable: tab.commentableAnchors(of: shown), onComment: { anchor, start in tab.startComment(at: anchor, from: start) },
            commentRange: { tab.commentRange(from: $0, to: $1) }, commented: tab.commentedAnchors(of: shown),
            whitespace: WhitespaceToggle(hides: tab.hidesWhitespace) { Task { await tab.setHidesWhitespace(!tab.hidesWhitespace) } },
            onGitHub: tab.fileOnGitHub(file),
            moves: tab.moves(in: file.path), onShowMove: { tab.showMove(to: $0) },
            revealLine: tab.revealingLine.flatMap { $0.path == file.path ? $0 : nil }, onRevealed: { tab.revealingLine = nil },
            scopes: tab.hunkScopes(of: file), onRevealScope: { lines in Task { await tab.revealScope(of: file, lines: lines) } }
        )
        // Read when shown, so the lines after the last hunk can be offered as well.
        .task(id: ShownFile(choice: tab.shownChoice, path: file.path)) { await tab.readContext(of: file) }
    }

    private var failureTitle: String {
        if case .commit = tab.shownChoice { "Couldn't diff this commit" } else { "Couldn't diff these changes" }
    }

    private func review(of file: FileDiff) -> FileReview {
        let isViewed = tab.viewedState(of: file.path).isViewed
        let hasNext = tab.nextUnviewedFile(after: file.id) != nil
        // Only once the shown commit has no file left to review does moving on go to the next.
        let nextCommit = hasNext ? nil : tab.nextCommit
        let label = if hasNext {
            isViewed ? "Next unreviewed file" : "Mark reviewed · next file"
        } else if let nextCommit {
            isViewed ? "Next commit · \(shortened(nextCommit.headline))" : "Mark reviewed · next commit"
        } else if isViewed {
            switch tab.shownChoice {
            case .all: "All files reviewed"
            case .commit: "All this commit's files reviewed"
            case .since: "All these files reviewed"
            }
        } else {
            "Mark reviewed · last file"
        }
        let pullHint = switch (hasNext, isViewed) {
        case (true, false): "Pull to mark reviewed and move on"
        case (true, true): "Pull for the next unreviewed file"
        case (false, false): nextCommit == nil ? "Pull to mark the last file reviewed" : "Pull to mark reviewed and go to the next commit"
        case (false, true): nextCommit == nil ? label : "Pull for the next commit"
        }
        return FileReview(
            isViewed: isViewed,
            toggleViewed: { Task { await tab.toggleViewed(path: file.path) } },
            advanceLabel: label,
            pullHint: pullHint,
            markViewedAndAdvance: { Task { await tab.markViewedAndAdvance() } }
        )
    }

    /// A commit's headline cut short enough to sit in the footer's button.
    private func shortened(_ headline: String) -> String {
        let limit = 48
        return headline.count > limit ? headline.prefix(limit - 1).trimmingCharacters(in: .whitespaces) + "…" : headline
    }
}

/// Picks whether the files show the whole PR's changes or one commit's, as on github.com: a
/// button naming what's shown and how much it changes opens a list of the choices, each with its
/// whole first line and how much it changes. It's drawn as a sidebar row like Conversation's, but
/// never as selected, being a choice of what the files show rather than a place to go.
struct CommitPicker: View {
    @Bindable var tab: PullRequestTab
    let commits: [PullRequestCommit]
    @State private var isHovered = false

    var body: some View {
        Button { tab.isPickingCommit = true } label: {
            HStack(spacing: 4) {
                Label { shownLabel.lineLimit(1).truncationMode(.tail) } icon: {
                    Image(systemName: "clock.arrow.circlepath")
                }
                // Room for a commit's short oid at least, however narrow the sidebar.
                .frame(minWidth: 90, maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 4)
                // Kept whole, truncating the name instead; when narrow, the line counts alone.
                if let stat = tab.diffStat(of: tab.pendingChoice ?? tab.shownChoice) {
                    ViewThatFits(in: .horizontal) {
                        DiffStatLabel(stat: stat).fixedSize()
                        LineCounts(additions: stat.additions, deletions: stat.deletions).fixedSize()
                    }
                    .layoutPriority(1)
                }
                DelayedSpinner(isActive: tab.isReplacingShownChanges)
                    .help(tab.reloading == nil ? "Diffing…" : "Reloading the diff…")
                Image(systemName: "chevron.down")
                    .imageScale(.small)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .background(CommitPickerMarker())
        .popover(isPresented: $tab.isPickingCommit, arrowEdge: .bottom) {
            CommitList(tab: tab, commits: commits)
        }
        // Counted as soon as the commits are shown, so the list opens complete; it's cheap.
        .task(id: CommitCounts(commits: commits.map(\.oid), ignoresWhitespace: tab.hidesWhitespace)) { await tab.countCommitChanges() }
        // Likewise each earlier head the viewer saw, fetched first if the checkout lacks it.
        .task(id: tab.anchors) { await tab.prepareAnchors() }
        .background(
            isHovered || tab.isPickingCommit ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear),
            in: RoundedRectangle(cornerRadius: 5)
        )
        .onHover { isHovered = $0 }
        // Sits right under the Conversation row, whose own padding spaces them.
        .padding([.horizontal, .bottom], 8)
    }

    /// A commit's whole message while it's shown, as the label has room for only its headline.
    private var help: String {
        if case let .commit(oid) = tab.pendingChoice ?? tab.shownChoice, let commit = commits.first(where: { $0.oid == oid }) {
            return commit.message
        }
        return "Show the changes of the whole PR, of one commit, or since you last saw it"
    }

    /// Names the changes picked at once, even while they're still being diffed.
    private var shownLabel: Text {
        switch tab.pendingChoice ?? tab.shownChoice {
        case let .since(anchor):
            return Text(verbatim: anchorTitle(anchor))
        case let .commit(oid):
            if let commit = commits.first(where: { $0.oid == oid }) {
                return Text(verbatim: String(commit.oid.prefix(7))).monospaced() + Text(verbatim: "  \(commit.headline)")
            }
        case .all:
            break
        }
        return Text(verbatim: allCommitsTitle(commits.count))
    }
}

/// The choices of changes to show, each with its diff-stat, the shown one ticked: the whole PR's,
/// then those since the viewer last reviewed it or last opened it, and those of force-pushes
/// asked for from the conversation, then each commit's. A click picks one; the arrow keys move
/// between them and Return picks. Changes that turn out to be none, as after only a rebase, or
/// that can't be fetched, can't be picked, and say why when hovered.
struct CommitList: View {
    @Bindable var tab: PullRequestTab
    let commits: [PullRequestCommit]
    @State private var highlighted: ChangesChoice?
    @FocusState private var isFocused: Bool

    var body: some View {
        let anchors = tab.anchors
        List(selection: $highlighted) {
            row(.all, title: allCommitsTitle(commits.count), oid: nil)
            ForEach(anchors, id: \.self) { anchor in
                anchorRow(anchor)
            }
            Section("Commits") {
                ForEach(commits) { commit in
                    row(.commit(commit.oid), title: commit.headline, oid: commit.oid)
                }
            }
        }
        .contextMenu(forSelectionType: ChangesChoice.self) { _ in } primaryAction: { choices in
            if let choice = choices.first { pick(choice) }
        }
        .focused($isFocused)
        // Wide enough that most first lines fit whole; longer ones wrap.
        .frame(width: 480, height: min(CGFloat(commits.count + anchors.count + 1) * 60 + 50, 480))
        .onAppear {
            highlighted = shown
            isFocused = true
        }
    }

    /// The choice last picked, ticked even while it's still being diffed.
    private var shown: ChangesChoice {
        tab.pendingChoice ?? tab.shownChoice
    }

    private func row(_ choice: ChangesChoice, title: String, oid: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            tick(choice)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    stat(of: choice)
                    Spacer(minLength: 0)
                    if let oid {
                        Text(verbatim: String(oid.prefix(7)))
                            .monospaced()
                            .foregroundStyle(.tertiary)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture { pick(choice) }
        .tag(choice)
    }

    /// The changes since an earlier head: named for how the viewer saw it, its stat, when they
    /// saw it and its short oid, which a force-push's names already have. Until they can be
    /// shown it's dimmed and can't be picked; when they can't be at all, the row says why in
    /// brief, and in full when hovered.
    private func anchorRow(_ anchor: ChangesAnchor) -> some View {
        let choice = ChangesChoice.since(anchor)
        let state = tab.anchorState(of: anchor)
        let isReady = state == .ready
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            tick(choice)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: anchorTitle(anchor))
                    .foregroundStyle(isReady ? .primary : .tertiary)
                HStack(spacing: 8) {
                    switch state {
                    case .ready:
                        stat(of: choice)
                    case .onlyRebased:
                        Label(anchor.kind == .forcePush ? "Only rebased, no changes" : "Only rebased since, no changes", systemImage: "info.circle")
                    case .failed:
                        Label("Couldn't fetch \(String(anchor.oid.prefix(7)))", systemImage: "exclamationmark.triangle")
                    case .checking, nil:
                        // Holds the row's height until it's looked at.
                        Text(verbatim: " ")
                    }
                    Spacer(minLength: 0)
                    if let at = anchor.at {
                        EveryMinute { now in
                            Text(verbatim: "\(anchorVerb(anchor.kind)) \(at.ago(now: now))")
                                .foregroundStyle(.tertiary)
                        }
                    }
                    // Their titles name it already.
                    if anchor.kind != .forcePush, anchor.kind != .commit {
                        Text(verbatim: String(anchor.oid.prefix(7)))
                            .monospaced()
                            .foregroundStyle(.tertiary)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .background {
            if let help = HoverHelp(anchor: anchor, state: state) {
                HoverPopoverAnchor(content: help)
            }
        }
        .onTapGesture { pick(choice) }
        .tag(choice)
        .selectionDisabled(!isReady)
    }

    private func tick(_ choice: ChangesChoice) -> some View {
        Image(systemName: "checkmark")
            .font(.caption.bold())
            .opacity(choice == shown ? 1 : 0)
    }

    @ViewBuilder
    private func stat(of choice: ChangesChoice) -> some View {
        if let stat = tab.diffStat(of: choice) {
            DiffStatLabel(stat: stat)
        } else {
            // Holds the row's height until the changes are counted.
            Text(verbatim: " ")
        }
    }

    private func pick(_ choice: ChangesChoice) {
        if case let .since(anchor) = choice, tab.anchorState(of: anchor) != .ready { return }
        tab.isPickingCommit = false
        Task { await tab.show(choice) }
    }
}

/// A title and its explanation, in a popover as the checks' is, opened by resting the pointer on
/// what it explains.
struct HoverHelp: HoverPopoverContent {
    let title: String
    let detail: String
    var onPointerOver: (Bool) -> Void = { _ in }
    var onOpen: () -> Void = {}

    init(title: String, detail: String) {
        self.title = title
        self.detail = detail
    }

    /// Why the changes since an earlier head can't be shown. Nil when they can, or until that's
    /// known.
    init?(anchor: ChangesAnchor, state: AnchorState?) {
        let oid = String(anchor.oid.prefix(7))
        let since = switch anchor.kind {
        case .lastReview: "Only rebased since you last reviewed it, at \(oid)"
        case .lastOpened: "Only rebased since you last opened it, at \(oid)"
        case .forcePush: "Only rebased by this push"
        case let .othersReview(logins): "Only rebased since \(reviewsOf(logins)), at \(oid)"
        case .commit: "Only rebased since \(oid)"
        }
        switch state {
        case .onlyRebased:
            self.init(title: since, detail: "It was moved onto a newer base without any change of its own, so there's nothing new to review.")
        case let .failed(message):
            self.init(title: "Couldn't fetch \(oid) from the remote", detail: message)
        case .ready, .checking, nil:
            return nil
        }
    }

    /// Why a file's changes since an earlier head include its base's.
    static let unseparated = HoverHelp(
        title: "Couldn't separate from the rebase",
        detail: "The PR was rebased since, and this file's earlier changes don't apply cleanly to its new base, so this shows everything that changed in it since, its base's changes included."
    )

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: title)
                .font(.headline)
            Text(verbatim: detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(width: 320, alignment: .leading)
        .onHover(perform: onPointerOver)
    }
}

/// The files to review as a tree of their directories, or in dependency order as groups of
/// files each named with its directory, each file with its viewed state; then those hidden as
/// vendored, lockfiles or generated as a second tree, which can be shown and marked reviewed
/// too but are passed over when moving on. The order is picked above the list.
struct ReviewFileList: View {
    @Bindable var tab: PullRequestTab
    /// Nil while being diffed.
    let changes: ReviewChanges?
    let selection: Binding<FileDiff.ID?>
    /// Directories folded shut, by tree; every one starts open.
    @State private var collapsed: [String: Set<String>] = [:]
    @FocusState private var isFocused: Bool
    @Environment(\.controlActiveState) private var activeState

    var body: some View {
        List(selection: selection) {
            if let changes {
                let files = Dictionary(changes.files.map { ($0.path, $0) }) { first, _ in first }
                if tab.isOrderingFiles {
                    // Held rather than shown by folder, so the files don't move under the reviewer.
                    OrderingFiles()
                } else if let groups = tab.fileGroups {
                    ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                        Section {
                            ForEach(group.files, id: \.self) { path in
                                if let file = files[path] {
                                    row(path, showsDirectory: true, help: dependencyHelp(path)) { ReviewLineCounts(file: file) }
                                }
                            }
                        } header: {
                            Text(verbatim: group.isStandalone ? "Standalone (\(group.files.count))" : "Group \(index + 1) (\(group.files.count))")
                        }
                    }
                } else {
                    Section {
                        FileTreeRows(tree: FileTree(paths: files.keys), collapsed: collapsed(in: "review")) { path in
                            if let file = files[path] {
                                row(path) { ReviewLineCounts(file: file) }
                            }
                        }
                    }
                }
                if !changes.hidden.isEmpty {
                    let hidden = Dictionary(changes.hidden.map { ($0.path, $0) }) { first, _ in first }
                    Section {
                        FileTreeRows(tree: FileTree(paths: hidden.keys), collapsed: collapsed(in: "hidden")) { path in
                            if let file = hidden[path] {
                                row(path, help: file.renamedFrom.map { "\($0) → \(file.path)" }) { HiddenFileChange(file: file) }
                            }
                        }
                    } header: {
                        Text(verbatim: "Vendored, lockfiles and generated (\(changes.hidden.count))")
                    }
                }
            }
        }
        .focused($isFocused)
        .safeAreaInset(edge: .top, spacing: 0) {
            FileOrderPicker(tab: tab)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                // So rows scrolled under it don't show through.
                .background(.bar)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                if let error = tab.viewedStateError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.diffDanger)
                        .lineLimit(2)
                        .help(error)
                }
                if let changes {
                    Text(verbatim: "\(changes.files.count { tab.viewedState(of: $0.path).isViewed }) of \(changes.files.count) reviewed")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            // So rows scrolled under it don't show through.
            .background(.bar)
        }
    }

    private func row(_ path: String, showsDirectory: Bool = false, help: String? = nil, @ViewBuilder trailing: () -> some View) -> some View {
        ReviewFileRow(path: path, showsDirectory: showsDirectory, unresolvedThreads: tab.unresolvedThreadCount(of: path) ?? 0, state: tab.viewedState(of: path), isUnseparated: tab.unseparatedPaths.contains(path), conflictsWith: conflicts(path), trailing: trailing())
            // SwiftUI's List doesn't tell a row it's on the accent-coloured selection, so the
            // row is told here: selected, with the list focused in the key window.
            .environment(\.backgroundProminence, isEmphasized(path) ? .increased : .standard)
            .help(help ?? path)
            .tag(Optional(path))
    }

    /// `path`, then the changed files it's linked to and from and why, as its row's tooltip in
    /// dependency order.
    private func dependencyHelp(_ path: String) -> String {
        guard let graph = tab.shownFileGraph else { return path }
        func listed(_ links: [DependencyLink], file: KeyPath<DependencyLink, String>) -> String {
            links.sorted { ($0[keyPath: file], $0.reason) < ($1[keyPath: file], $1.reason) }
                .map { "\($0[keyPath: file]) (\($0.reason.label))" }.joined(separator: ", ")
        }
        let uses = graph.links.filter { $0.from == path && $0.reason != .module }
        let usedBy = graph.links.filter { $0.to == path && $0.reason != .module }
        let mates = graph.links.filter { $0.reason == .module }.compactMap { $0.from == path ? $0.to : $0.to == path ? $0.from : nil }.sorted()
        return ([path] + (uses.isEmpty ? [] : ["Uses " + listed(uses, file: \.to)]) + (usedBy.isEmpty ? [] : ["Used by " + listed(usedBy, file: \.from)]) + (mates.isEmpty ? [] : ["Same module as " + mates.joined(separator: ", ")])).joined(separator: "\n")
    }

    /// The base `path` conflicts with, once the conflicting files have been found.
    private func conflicts(_ path: String) -> String? {
        guard case let .found(paths)? = tab.conflictedFiles, paths.contains(path) else { return nil }
        return tab.pullRequest.baseRefName
    }

    private func isEmphasized(_ path: String) -> Bool {
        selection.wrappedValue == path && isFocused && activeState == .key
    }

    private func collapsed(in tree: String) -> Binding<Set<String>> {
        Binding { collapsed[tree] ?? [] } set: { collapsed[tree] = $0 }
    }
}

/// Where the files will be while they're being ordered: nothing at first, as that's usually
/// quick, then a spinner if it isn't.
private struct OrderingFiles: View {
    @State private var isSlow = false

    var body: some View {
        HStack(spacing: 6) {
            if isSlow {
                ProgressView().controlSize(.small)
                Text("Ordering files…").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
        .selectionDisabled()
        .accessibilityIdentifier("ordering-files")
        .task {
            try? await Task.sleep(for: .milliseconds(200))
            isSlow = true
        }
    }
}

/// Picks how the file list orders the files: by directory, or by their dependencies on each
/// other either way up.
struct FileOrderPicker: View {
    let tab: PullRequestTab

    var body: some View {
        Picker("Order", selection: Binding(get: { tab.fileOrder }, set: { order in Task { await tab.setFileOrder(order) } })) {
            ForEach(FileOrder.allCases, id: \.self) { order in
                Text(order.title).tag(order)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .help("List the files by directory, or by what uses what: top down puts each file before those it uses, bottom up after them")
        .accessibilityIdentifier("file-order")
    }
}

extension DependencyLink.Reason {
    /// Why, in a word or two, as a row's tooltip says.
    var label: String {
        switch self {
        case .imports: "imports"
        case .interface: "interface"
        case .names: "names"
        case .path: "path"
        case .convention: "convention"
        case .declares: "types"
        case .story: "story"
        case .tests: "tests"
        case .describes: "readme"
        case .module: "module"
        }
    }
}

extension FileOrder {
    var title: String {
        switch self {
        case .directories: "Folders"
        case .topDown: "Top down"
        case .bottomUp: "Bottom up"
        }
    }

    var menuTitle: String {
        switch self {
        case .directories: "By Folder"
        case .topDown: "Top Down, Each File Before What It Uses"
        case .bottomUp: "Bottom Up, Each File After What It Uses"
        }
    }
}

/// A tree's nodes as list rows, each stepped in by its depth: each directory a row that folds
/// it shut or opens it on a click, and each file the row `file` makes for its path. Directories
/// take no tag, so only files can be selected.
struct FileTreeRows<FileRow: View>: View {
    let tree: FileTree
    /// The paths of the directories folded shut.
    @Binding var collapsed: Set<String>
    @ViewBuilder let file: (String) -> FileRow

    var body: some View {
        ForEach(tree.rows(collapsed: collapsed)) { row in
            Group {
                switch row.node {
                case let .directory(directory):
                    directoryRow(directory)
                case let .file(path):
                    file(path)
                }
            }
            // About as far a level as github.com's tree steps in, to keep the sidebar's width for names.
            .padding(.leading, CGFloat(row.depth) * 12)
        }
    }

    private func directoryRow(_ directory: FileTree.Directory) -> some View {
        let isCollapsed = collapsed.contains(directory.path)
        return Button {
            if isCollapsed { collapsed.remove(directory.path) } else { collapsed.insert(directory.path) }
        } label: {
            HStack(spacing: 6) {
                // As wide as a file row's leading space, so a directory's symbol lines up with
                // its siblings'.
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
                Image(systemName: "folder").foregroundStyle(.secondary)
                Text(verbatim: directory.name)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The ForEach tags every row with its id, so without this the list would select a
        // directory, which has nothing to show.
        .selectionDisabled()
        .background(DirectoryRowMarker())
        .help(directory.path)
    }
}

/// A file in the list on one line: its name and open conversations, dimmed once viewed, flagged
/// when it has changed since being viewed or conflicts with the base, then a tick once viewed
/// and `trailing` at the end.
/// The tick's slot is kept when there's no tick, so marking a file doesn't shift its row.
/// Selected in a key window, it all takes the selection's foreground, undimmed, as Finder's
/// sidebar does, since colours and fading don't read on the accent background.
struct ReviewFileRow<Trailing: View>: View {
    let path: String
    /// Whether its directory follows its name, as when the list isn't a tree.
    var showsDirectory = false
    let unresolvedThreads: Int
    let state: FileViewedState
    /// Whether its changes since a rebase couldn't be told apart from the rebase's.
    var isUnseparated = false
    /// The base it conflicts with, if it does.
    var conflictsWith: String? = nil
    let trailing: Trailing
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        HStack(spacing: 6) {
            // As wide as a directory's chevron, so a file's symbol lines up with its sibling
            // folders' and sits right of its parent's.
            Color.clear.frame(width: 14, height: 14)
            HStack(spacing: 6) {
                FileName(path: path, showsDirectory: showsDirectory)
                UnresolvedThreadCount(count: unresolvedThreads)
            }
            .opacity(dimming)
            if state == .dismissed {
                Text("changed")
                    .font(.caption2)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .foregroundStyle(.secondary)
                    .overlay(Capsule().strokeBorder(.secondary.opacity(0.5)))
                    .help("Changed since you reviewed it")
                    .fixedSize()
            }
            if isUnseparated {
                UnseparatedBadge(label: "rebase")
            }
            if let conflictsWith {
                Text("conflict")
                    .font(.caption2)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .foregroundStyle(prominence.rowStyle(.diffDanger))
                    .overlay(Capsule().strokeBorder(prominence.rowStyle(.diffDanger)))
                    .help("Conflicts with \(conflictsWith)")
                    .fixedSize()
                    .accessibilityIdentifier("conflict-marker")
            }
            Spacer(minLength: 4)
            // A clear view holds the slot, as an empty one takes no room in a stack.
            Color.clear
                .frame(width: 14, height: 14)
                .overlay {
                    if state.isViewed {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(prominence.rowStyle(.diffSuccess))
                    }
                }
            trailing
                .fixedSize()
                .opacity(dimming)
        }
    }

    private var dimming: Double {
        state.isViewed && prominence != .increased ? 0.5 : 1
    }
}

/// Marks a file whose changes since a rebase couldn't be told apart from the rebase's, so its
/// diff includes its base's changes, explained when hovered.
struct UnseparatedBadge: View {
    let label: String

    var body: some View {
        Text(verbatim: label)
            .font(.caption2)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .foregroundStyle(.secondary)
            .overlay(Capsule().strokeBorder(.secondary.opacity(0.5)))
            .fixedSize()
            .background(HoverPopoverAnchor(content: HoverHelp.unseparated))
    }
}

/// A file to review's line counts, or for one with no lines counted, what happened to it.
struct ReviewLineCounts: View {
    let file: FileDiff

    var body: some View {
        if file.additions == 0 && file.deletions == 0 {
            Text(file.isBinary ? "binary" : file.isWhitespaceOnly ? (file.hidesFormatting ? "formatting" : "whitespace") : file.change.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
        } else {
            LineCounts(additions: file.additions, deletions: file.deletions)
        }
    }
}

/// What happened to a hidden file where that says more than its counts, then its counts, or
/// that it's binary.
struct HiddenFileChange: View {
    let file: ChangedFile

    var body: some View {
        HStack(spacing: 6) {
            if file.change != .modified {
                Text(file.change.summary).foregroundStyle(.secondary)
            }
            if file.isBinary {
                Text("binary").foregroundStyle(.secondary)
            } else {
                LineCounts(additions: file.additions, deletions: file.deletions)
            }
        }
        .font(.caption)
    }
}

/// How many conversations on a file are still open, beside its name; nothing when none are.
struct UnresolvedThreadCount: View {
    let count: Int

    var body: some View {
        if count > 0 {
            HStack(spacing: 2) {
                Image(systemName: "bubble.left")
                Text(verbatim: "\(count)")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize()
            .help(count == 1 ? "1 unresolved conversation" : "\(count) unresolved conversations")
        }
    }
}

/// Asks for the repo's checkout directory and hands it to `locate`, saying so if it's rejected.
@MainActor
func locateCheckout(of repository: String, startingAt directory: URL?, locate: @escaping @MainActor (URL) async throws -> Void) {
    let panel = NSOpenPanel()
    panel.message = "Choose the local checkout of \(repository)"
    panel.prompt = "Choose"
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.directoryURL = directory
    guard panel.runModal() == .OK, let chosen = panel.url else { return }
    Task {
        do {
            try await locate(chosen)
        } catch {
            let alert = NSAlert()
            alert.messageText = "That isn't a checkout of \(repository)"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}

/// Asks for the folders checkouts are in, several at once, then hands them to `choose`, saying
/// if they couldn't be kept. A snapshot run shows no panel: a fixture run chooses its checkouts,
/// and any other chooses nothing.
@MainActor func chooseCheckoutFolders(startingAt directory: URL?, choose: @escaping @MainActor ([URL]) async throws -> Void) {
    let folders: [URL]
    if SnapshotRun.refuses("chooseCheckoutFolders") {
        guard let checkouts = FixtureRun.checkouts else { return }
        folders = [checkouts]
    } else {
        let panel = NSOpenPanel()
        panel.message = "Choose the folders your git checkouts are in. Loupe looks in each for a folder named after a pull request's repository."
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = true
        panel.directoryURL = directory ?? URL.homeDirectory
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        folders = panel.urls
    }
    Task {
        do {
            try await choose(folders)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't save the checkout folders"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}

/// The repo's name without its owner.
func repositoryName(_ pullRequest: PullRequestSummary) -> String {
    pullRequest.repository.split(separator: "/").last.map(String.init) ?? pullRequest.repository
}

/// A directory's path with the home directory as `~`.
func tildePath(_ directory: URL) -> String {
    (directory.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath
}

/// The commits counted, and whether whitespace is, for counting again when either changes.
private struct CommitCounts: Equatable {
    let commits: [String]
    let ignoresWhitespace: Bool
}

/// Which file is shown of which changes, for work done once per file shown.
private struct ShownFile: Equatable {
    let choice: ChangesChoice
    let path: String
    var ignoresWhitespace = false
}

/// `3 files  +42 −7`, as github.com counts them, with no thousands separators: the lines coloured
/// as in the file rows, so the size of a change reads at a glance, and the file count secondary.
private struct DiffStatLabel: View {
    let stat: DiffStat

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: "\(stat.files) \(stat.files == 1 ? "file" : "files")")
                .foregroundStyle(.secondary)
            LineCounts(additions: stat.additions, deletions: stat.deletions)
        }
        .font(.caption.monospacedDigit())
    }
}

/// An empty view behind the commit picker's button, so a snapshot run can find where it is.
struct CommitPickerMarker: NSViewRepresentable {
    final class Marker: NSView {}

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {}
}

/// An empty view behind the Conversation row, so a snapshot run can find where it is.
struct ConversationRowMarker: NSViewRepresentable {
    final class Marker: NSView {}

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {}
}

/// Marks a directory row in the file tree, so a snapshot run can find it to click.
struct DirectoryRowMarker: NSViewRepresentable {
    final class Marker: NSView {}

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {}
}

/// The header's info, merge and reviews sections, top-aligned on one row. The merge section is
/// centred about 70% across whatever else is there, moving left only to clear the reviewers,
/// and the info section is given what's left before it, so a long title truncates instead.
private struct HeaderLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
            ?? subviews.reduce(0) { $0 + $1.sizeThatFits(.unspecified).width } + 2 * spacing
        let height = frames(width: width, subviews: subviews).map(\.maxY).max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(width: CGFloat, subviews: Subviews) -> [CGRect] {
        guard subviews.count == 3 else { return subviews.map { _ in .zero } }
        let (info, merge, reviews) = (subviews[0], subviews[1], subviews[2])
        let reviewsSize = reviews.sizeThatFits(.unspecified)
        let reviewsX = width - reviewsSize.width
        // The space left of the reviewers, less a gap when they're there.
        let end = reviewsSize.width > 0 ? reviewsX - spacing : width
        let centre = width * Self.mergeCentre
        let mergeSize = merge.sizeThatFits(ProposedViewSize(width: max(0, min(Self.mergeMaxWidth, 2 * (end - centre))), height: nil))
        let mergeX = min(centre - mergeSize.width / 2, end - mergeSize.width)
        let infoWidth = max(0, mergeSize.width > 0 ? mergeX - spacing : end)
        let infoSize = info.sizeThatFits(ProposedViewSize(width: infoWidth, height: nil))
        return [
            CGRect(x: 0, y: 0, width: infoWidth, height: infoSize.height),
            CGRect(origin: CGPoint(x: mergeX, y: 0), size: mergeSize),
            CGRect(origin: CGPoint(x: reviewsX, y: 0), size: reviewsSize),
        ]
    }

    private static let mergeCentre: CGFloat = 0.7
    /// How wide a refused merge's message may grow before it wraps.
    private static let mergeMaxWidth: CGFloat = 240
}

/// Names the whole PR's changes by how many commits the picker can step through; before the
/// commits are listed there's no count to give.
private func allCommitsTitle(_ count: Int) -> String {
    switch count {
    case 0: "All commits"
    case 1: "All 1 commit"
    default: "All \(count) commits"
    }
}

/// How the changes since an earlier head are named in the picker.
private func anchorTitle(_ anchor: ChangesAnchor) -> String {
    switch anchor.kind {
    case .lastReview: "Since your last review"
    case .lastOpened: "Since you last opened it"
    case .forcePush: "Force-push \(anchor.oid.prefix(7)) → \(anchor.head?.prefix(7) ?? "head")"
    case let .othersReview(logins): "Since \(reviewsOf(logins))"
    case .commit: "Since \(anchor.oid.prefix(7))"
    }
}

/// Others' reviews by name: "alice's review", "alice's and bob's reviews".
private func reviewsOf(_ logins: [String]) -> String {
    "\(logins.map { "\($0)'s" }.formatted(.list(type: .and))) \(logins.count == 1 ? "review" : "reviews")"
}

/// What happened when the earlier head was seen or replaced, before when it did.
private func anchorVerb(_ kind: ChangesAnchor.Kind) -> String {
    switch kind {
    case .lastReview, .othersReview: "reviewed"
    case .lastOpened: "opened"
    case .forcePush: "pushed"
    case .commit: "committed"
    }
}

/// A wait for git, centred in the space it will fill: a small spinner over what's happening in
/// secondary text, and what it's happening to below that.
struct LoadingLabel: View {
    let title: String
    var detail: String?

    var body: some View {
        VStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(verbatim: title)
                .foregroundStyle(.secondary)
            if let detail {
                Text(verbatim: detail)
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A small spinner shown only once work has gone on a moment, so quick work doesn't flicker it.
struct DelayedSpinner: View {
    let isActive: Bool
    @State private var isShown = false

    var body: some View {
        ProgressView()
            .controlSize(.mini)
            .opacity(isActive && isShown ? 1 : 0)
            .frame(width: isActive ? nil : 0)
            .task(id: isActive) { isShown = await settled(isActive) }
    }
}

/// Says quietly that a check made in the background failed, so stale content isn't taken as
/// current; the full error is in the tooltip.
struct BackgroundErrorLabel: View {
    let error: String

    var body: some View {
        Label("Couldn't check for changes: \(error)", systemImage: "exclamationmark.triangle")
            .truncationMode(.tail)
            .layoutPriority(-1)
            .help(error)
    }
}

extension View {
    /// Dims content that's about to be replaced and stops it taking clicks, until it is. The
    /// dimming waits a moment, so quick work doesn't flicker it.
    func dimmed(while isReplaced: Bool) -> some View {
        modifier(DimmedWhileReplaced(isReplaced: isReplaced))
    }
}

private struct DimmedWhileReplaced: ViewModifier {
    let isReplaced: Bool
    @State private var isDimmed = false

    func body(content: Content) -> some View {
        content
            .allowsHitTesting(!isReplaced)
            // A veil rather than opacity, which AppKit-backed lists apply layer by layer, so
            // rows would show through their own footer. Lifted at once when replaced, so the
            // new content never shows dimmed.
            .overlay {
                Color(nsColor: .windowBackgroundColor)
                    .opacity(isReplaced && isDimmed ? 0.5 : 0)
                    .animation(isReplaced && isDimmed ? .easeInOut(duration: 0.15) : nil, value: isReplaced && isDimmed)
                    .allowsHitTesting(isReplaced)
            }
            .task(id: isReplaced) { isDimmed = await settled(isReplaced) }
    }
}

/// `isActive` once it has stayed so for a moment, or false at once.
@MainActor
private func settled(_ isActive: Bool) async -> Bool {
    guard isActive else { return false }
    return (try? await Task.sleep(for: .milliseconds(150))) != nil
}

private extension DiffStep {
    /// What the step is doing, said in the detail pane.
    func title(of pullRequest: PullRequestSummary) -> String {
        switch self {
        case .resolvingCheckout: "Finding the local checkout…"
        case .fetching: "Fetching #\(pullRequest.number) from origin…"
        case .diffing: "Diffing…"
        }
    }

    /// What the step works on, under its title.
    func detail(of pullRequest: PullRequestSummary) -> String {
        switch self {
        case .resolvingCheckout: pullRequest.repository
        case .fetching: "\(pullRequest.repository) · \(pullRequest.headRefName)"
        case .diffing: "\(pullRequest.headRefName) → \(pullRequest.baseRefName)"
        }
    }

    /// The step said briefly, for the sidebar.
    var sidebarTitle: String {
        switch self {
        case .resolvingCheckout: "Finding the local checkout…"
        case .fetching: "Fetching from origin…"
        case .diffing: "Diffing…"
        }
    }
}

/// A sidebar row's fill: the accent while its section is shown, otherwise the commit picker's
/// hover tint while the pointer is over it.
func sidebarRowStyle(isShown: Bool, isHovered: Bool) -> AnyShapeStyle {
    isShown ? AnyShapeStyle(Color.accentColor) : isHovered ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear)
}

/// A pane kept while another section is shown, in an AppKit view of its own that's hidden with
/// it. Opacity and hit testing alone leave the AppKit views SwiftUI makes for it, a `List`'s
/// table and its rows' tooltips, live under the pointer over whatever is shown.
struct KeptPane<Content: View>: NSViewRepresentable {
    let isShown: Bool
    let content: Content

    func makeNSView(context: Context) -> NSHostingView<Content> {
        let view = NSHostingView(rootView: content)
        // It takes the size it's given, as the pane would in the stack.
        view.sizingOptions = []
        return view
    }

    func updateNSView(_ view: NSHostingView<Content>, context: Context) {
        view.rootView = content
        view.isHidden = !isShown
    }
}
