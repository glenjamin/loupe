# Loupe: goals and design decisions

Loupe is a native macOS app for reviewing GitHub pull requests. It exists because reviewing on github.com is slow for repos that vendor dependencies, and because a local app can lean on local checkouts in ways a web page can't.

## Goals

- Review PRs faster than on github.com, for one person, on a Mac.
- Vendored and generated files never get in the way: excluded from diffs by default, not merely collapsed.
- The app is usable the moment it opens, with whatever it already knows, and refreshes in the background.
- Keyboard-driven review once the basics are in place.

## Decisions

Each entry says what we chose and why, so a later change can be made knowingly. Add new ones at the end; don't rewrite old ones, note the reversal instead.

### Native app, not a browser extension

A browser extension would get commenting and review submission free, but rides GitHub's frequently changing React DOM, a maintenance tax with a low ceiling. A native app can use local checkouts, cache locally, and own its layout and keyboard model. As a complement, `linguist-generated=true` in a repo's `.gitattributes` collapses files on github.com for everyone; `linguist-vendored` only affects language stats.

### SwiftUI + AppKit, built with SwiftPM, no Xcode project

SwiftPM links AppKit and SwiftUI fine, so there's no `.xcodeproj`, but the build needs Xcode's toolchain: from the macOS 27.2 SDK, SwiftUI's `@State` is a macro whose plugin ships only with Xcode. Pure logic targets have no AppKit dependency, so they test headlessly.

### Diffs come from local checkouts only, never from the API

`git diff` gives full-file context, pathspec exclusions, and no rate limit or file cap; the API's file list on a Go repo was almost all `vendor/`, and REST omits large files' patches and caps the count. So a PR can only be reviewed when its repo is checked out. Checkouts are shared with other tools, so Loupe never touches branches, the index or the working tree; its one write is fetching the PR head into `refs/loupe/pull/<N>/head`, avoiding `FETCH_HEAD`, which another fetch can overwrite. Merged PRs take their merge-base from the API's `baseRefOid`, as the local default branch has moved on and the diff would be empty.

### GitHub GraphQL for metadata; REST only where it is the better fit

One GraphQL search returns a PR list with CI, review decision, branches and author; REST search needs several more requests per PR under a tight rate limit. REST stays for `POST /markdown` (GitHub-faithful rendering) and notifications. Gotchas: CircleCI reports as legacy `StatusContext`s, not check runs, so CI handling covers both; a thread's `line` plus `diffSide` is a file line number, not a diff position, and outdated threads have `line: null`.

### Auth is borrowed from the `gh` CLI

The app runs `gh auth token` per request and never stores the token. Fine for a personal tool; Device Flow OAuth is the path if it's ever shared.

### A local SQLite copy is what the UI shows; GitHub is synced into it

SQLite via GRDB, with `ValueObservation` for live UI. Launch shows stored rows at once and refreshes in the background; a failed refresh keeps the rows and shows a banner, never a blank list. Rows have real columns, not a JSON blob, and list membership is separate from the PR row, as one PR can be in several lists. DuckDB was rejected: small row-at-a-time upserts suit SQLite, and its Swift binding lacks migrations and observation; its `sqlite` extension can still read the file for analytics.

### Refresh is incremental after the first load

A list's first load pages `is:open` fully; later refreshes ask for `updated:>=` the last sync minus an overlap, without `is:open`, so merges and closes arrive as state changes rather than absences. Fulfilled review requests are the gap, as a reviewed PR stops matching `review-requested:@me` silently, so a `nodes(ids:)` check over the to-review column catches them. Team-level requests are kept, since team membership isn't cheaply knowable.

### Checkout folders are chosen on first launch and searched for checkouts, whose locations live in the database

Search folders are asked for by a banner rather than a panel at launch, so the lists can be read first; fixed roots would be one machine's layout. They live in `~/.config/loupe/config.json`, not the database, so they can be hand-edited or kept with dotfiles. A `localRepo` table maps `owner/name` to a path; unknown repos are looked up by exact directory name, accepted only as a top-level git repo with a remote for that repo (see "A checkout matches a repo by any of its remotes"). Misses aren't stored, so they retry; a vanished path is re-resolved.

### The diff view is one `NSTextView` with lazy layout

One attributed string per file, TextKit 1 with non-contiguous layout. Row backgrounds are painted in the layout manager, because painting in the view silently forced layout of the whole file. A click yields `(path, side, line)`, the anchor GraphQL review threads use.

### One window, with the app's own tab strip

One window, with our own strip under the title bar: a "PRs" button, then a two-row tab per open PR, so several reviews stay in flight. The lists can't be closed and stay first. Tabs behave like a browser's, including drag to reorder, since tabs open in the order PRs were met, not worked through, and reopening closed tabs via the PR's link. Open tabs are stored and reopened at launch, so SwiftUI's window restoration is off to avoid duplicates.

Native window tabs were rejected: they can't be two-row, Glen wanted the lists as an always-there button, and as SwiftUI scenes they made stray windows and duplicated restored ones. So the window is an app-owned `NSWindow` and SwiftUI keeps only the menu bar, on a windowless `Settings` scene; side-by-side PR windows are given up. The strip is AppKit in the content, not the title bar, where SwiftUI strips lost clicks to window dragging. Each PR's view is kept hidden once made, so tabs keep diffs, scroll and web views.

### The tab strip scrolls when its tabs don't fit, behind a pinned "PRs" button

When tabs at their narrowest don't fit, they scroll sideways behind the pinned "PRs" button rather than squeezing further or spilling off; the vertical wheel scrolls them too, and the shown tab is kept in view. With scrolling as fallback, a tab's minimum width keeps `repo #number` readable.

### A tab says what its PR most needs in one coloured word

Each tab shows one word for what its PR most needs, in priority Merged/Closed, Conflicts, Draft, Changes requested, Approved, Open, so the strip shows which are done or stuck. A conflict outranks draft as it blocks either way; draft outranks review as it isn't up for review. Conflicts shows only once GitHub says `CONFLICTING`. Each word has its own colour so the dot a narrow tab shrinks it to still distinguishes them; Open avoids the accent blue, which clashed. As a tab narrows the word becomes the dot, then the repo name is cut, keeping the number.

### The window's title and toolbar follow the shown tab, declared at the window level

The title follows the shown tab. One toolbar is declared at the window level with per-tab items, since one declared by a tab's view would resize the title bar on every switch. Only the window's root hosting controller bridges toolbar and title, so they come from one root SwiftUI view wrapping the AppKit content.

### Producing a PR's diff leaves the checkout's other state alone

Fetches pass `--no-tags` and `--no-write-fetch-head`, changing only `refs/loupe/pull/<N>/head` and, if the base commit is missing, the base's remote-tracking ref. Hidden paths are excluded by pathspec, generated ones via `:(attr:…)`, and a second `--name-only` diff lists what was hidden so the count stays honest. An open tab keeps its PR row stored after it leaves both lists, so it can always be restored.

### Long diff rows wrap with a hanging indent, marked ↪ in the gutter

Rows soft-wrap by default, toggleable. Continuations indent past the code column, as a continuation starting exactly on it read as a new line, and get a faint "↪" in the empty line-number column, like Vim's `showbreak`; marking the broken line's end, as JetBrains and delta do, sits in the code and is harder to scan. The mark is drawn by the layout manager, not put in the text. Wrapping stays within non-contiguous layout, so large files cost the same and copy, find and clicks are untouched.

### Code is highlighted with tree-sitter, parsed per hunk

Each hunk's old and new sides are parsed with the file's tree-sitter grammar and coloured from its `highlights.scm`, as GitHub highlights diffs. Highlightr was rejected as regex grammars in JavaScriptCore, cruder than GitHub's; Neon does incremental editor highlighting, unneeded for a static render. Colours go in the layout manager's temporary attributes, as many runs in a large text storage cost several times as much, and large files paint plain first and colour from a background parse.

### Grammars come from CodeEditLanguages, not one upstream package each

One bundled package of prebuilt grammars rather than one per grammar: upstream manifests are maintained separately, several later releases fail to link under SwiftPM, and every language would be another dependency. The cost is a slightly slower Go grammar and a package unreleased since late 2024; missing grammars are vendored.

### Languages and hidden files follow GitHub Linguist, read at the head shown, except that only a root `vendor/` is vendored

Grammar choice and documentation paths come from Linguist's `languages.yml` and `documentation.yml`, vendored and converted to JSON by `Scripts/update-linguist.sh` so the app needs no YAML dependency, so Loupe highlights what GitHub does without hand-kept lists. Linguist's `vendor.yml` isn't used: GitHub doesn't hide vendored files in PR diffs, and the list, built for language stats, names ordinary source directories (`(^|/)cache/` would hide a Go `cache` package), and pruning it kept finding more. So only the root `vendor/` is hidden as vendored, alongside common lockfiles and generated code; `node_modules/`, `dist/` and nested `vendor/` are reviewed.

`.gitattributes` `linguist-*` attributes override all this, as on GitHub, read at the head of the changes shown, not the working tree, which is the user's on any branch. `git check-attr --source` needs git 2.40 and `/usr/bin/git` is 2.39, so the candidate `.gitattributes` blobs go into a throwaway index (`GIT_INDEX_FILE`) read with `check-attr --cached`, leaving the checkout untouched.

### The diff view reads like GitHub's

Line numbers and `+`/`-` markers form an inline text gutter, tagged so copies strip it, so clicks, find and copy work on one string. Paired deleted and added lines are diffed by token and changed words tinted, as GitHub does; too-dissimilar pairs, very long lines and whitespace-only changes get no emphasis.

### Open PRs follow GitHub as it changes; only new commits wait, and only on a PR being read

Open PRs notice changes via the notifications API polled with `If-Modified-Since`, as a 304 costs no rate limit and GitHub's `X-Poll-Interval` sets the pace; webhooks need admin rights per repo and a publicly reachable process. Notifications only name PRs to check; those are fetched by `nodes(ids:)` and stored, so the window compares stored rows whatever route an update came by. That lookup carries the commit, comment and thread counts, which pushed a full list search past GitHub's time limit. Without notification scope it falls back to polling every open PR. Notifications cover only threads the user participates in, nearly every PR Loupe opens; whether a bare push notifies is unconfirmed, and the lists' refresh still catches it.

When the stored row shows activity, the tab refetches its conversation, threads and viewed states in the background, debounced and never overlapping, and looks up checks and merge state through the lists' status lookup rather than widening the by-id query, keeping each query's cost known.

New commits are the exception: the diff is what a reviewer is partway through, so while reading, new commits bring a "New commits pushed" banner with Reload, as on github.com; a banner for comments too was noise. Arriving at a tab means nothing is in progress, so there new commits reload instead. A line comment with text keeps the banner, as it's anchored by line number and a reload would move it to another line of the new head. While commits wait, inline threads are placed from those fetched for the shown diff, as GitHub places threads by the current head's lines; the diff reads them through `placedThreads`, separate from the conversation's threads, so counts elsewhere can briefly differ. The conversation's web view restores its scroll across reloads from the app's own script world, and drafts are native so a refresh never touches them.

### The PR view is one pane, with Conversation at the top of the sidebar and shown from GitHub's own HTML

The sidebar always shows a Conversation row above the commit picker and files, and the pane shows the conversation or a file's diff, keeping files in reach; GitHub-style tabs were tried first. The row draws as a selected list row so it reads as the same navigation. PRs open on the conversation, as what a change is for is what to know before its diff, as github.com assumes.

The conversation is a web view built from GraphQL's `bodyHTML`, rendering as on github.com with no markdown engine of our own; the diff stays native. GitHub's timeline omits reviews that only reply in threads, so `reviewThreads` are fetched and shown under the review that started them. The web view and diff are kept hidden once made, so neither loses its place. The page is assembled in Swift, so it runs with no script under a CSP loading only GitHub's images.

### Viewed files sync with GitHub

"Viewed" is GitHub's `viewerViewedState`, read and written over GraphQL, so a review carries between Loupe and github.com; the file list is paged fully as vendored files swamp it. Changes show optimistically and are put back if refused. `DISMISSED` (changed by a later push) counts as not viewed. A key marks a file viewed and moves on; bare keys go through a monitor that steps aside while text can be typed, as menu shortcuts would take them from every field. Checking the header's box moves on; unchecking stays, as there's more to look at.

### Each file's diff ends in a footer that moves on, and pulling past it is pull-to-refresh

Each diff ends in a footer button that marks the file reviewed and moves on, since reaching the end is when a reviewer finishes. It lives in the clip view with a bottom inset, so the text view stays the document view and layout is untouched.

Pulling past it does the same, as Glen expected; as the only route it was too hard to reach, since a mouse wheel never pulls past the end. Progress is the finger travel of a live drag past the end, not the view's damped movement; it arms past a target, disarms on pulling back, fires only on lifting while armed, and momentum never counts. An ordinary trackpad scroll reaching the end spends its remaining travel past it, so such a drag counts only after a dwell and lead-in, while one that begins at the end skips the dwell. Travel counts at half rate, `SwipeRefreshLayout`'s numbers, so it feels resisting; the constants live in `OverscrollTrigger`, a pure type tested headlessly. The pull grows the bottom inset so AppKit's own scrolling holds it, and the rubber band is off for diffs. Rejected: measuring the rubber band (AppKit damps it); unresisted slack, which fired mid-drag; holding the clip view's bounds past the maximum, as MacPullToRefresh does, which AppKit reset on a file that exactly fits; and empty scrollable space below.

### Hidden files are listed, and diffed only when shown

Vendored, lockfile and generated files stay out of the main diff, as a vendor tree would slow every diff, but are listed in their own section, as a reviewer sometimes needs to check a bump. Their counts come from a cheap `--numstat`; each is diffed by literal pathspec (with a rename's old path) only when selected. Moving on and the reviewed count skip them, so the review keys never walk through vendored code.

### A commit picker shows one commit's changes, listing each commit's whole first line and diff-stat

A picker shows the whole PR or one commit, as on github.com. Commits come from `git log <merge-base>..<head>` in the checkout so they match the diff; a commit's changes are from its first parent, cached per tab by range so they can't go stale. Reviewed state stays per path, as GitHub keeps it. The picker is a plain sidebar row, as a bordered pop-up read as a form field, and never takes the selection fill, being a choice of what files show rather than a place. It opens a popover listing each commit's whole first line and diff-stat, since a menu would truncate titles and hide size, which is what a reviewer weighs in stepping through commits. Stats count only files to review, computed in the background so the popover opens complete.

### A checkout matches a repo by any of its remotes

A fork's checkout has the upstream as a non-`origin` remote, so its PRs were reported as having no checkout. A checkout now matches when any remote points at the repo, a plain clone preferred over a fork. Fetches use the matching remote, still writing only under `refs/loupe/`. The remote is looked up at fetch time rather than stored, so a renamed remote stays right. URLs are read before `insteadOf` rewriting, as that's what names the repo.

### Checks show as a bare glyph whose hover popover lists each check, looked up by id in small batches

Check state is a plain coloured glyph, as filled symbols were the loudest thing in a row. Hovering opens a popover listing each check, failing first, with links; a native tooltip was slow and plain text, so a reviewer waited on it and couldn't follow a check. It's an `NSPopover` from an AppKit anchor, not SwiftUI's `.popover`, so the anchor times the hover and the original window is made key again, as hovering mustn't take the keyboard from the list or diff.

Checks and merge state come from a lookup by id, not the searches, as asking the searches pushed them past GitHub's time limit. A check finishing doesn't change a PR's update time, so incremental searches never see it, and the lookup runs after each refresh over every stored open PR. Large batches failed with 502s or `RESOURCE_LIMITS_EXCEEDED` on `detailsUrl`, so batches are small, a few at once, each stored as it lands. Only the first 50 contexts of a commit are fetched.

### Conflicts show as a badge, from the same lookup by id as checks

A conflicting PR gets a quiet "Conflicts" badge; nothing shows while clean or unknown. GitHub computes `mergeable` lazily, answering `UNKNOWN` until done, so a fresh push may show nothing until a later refresh. It's in the checks lookup, not the searches, where it pushed a page past GitHub's time limit and mostly came back `UNKNOWN`. Other lookups leave the stored value alone.

### Reviewers show in the header on the viewer's own PRs, where they're asked and withdrawn

On the viewer's own PR (by login), the header lists reviewers as github.com's sidebar does, with plain symbols to stay quiet; the author's own reviews and unsubmitted ones aren't listed. A picker requests people and teams via `requestReviews` with `union: true`, so others stay asked; a token that can't read teams still finds people. Changes are optimistic and put back with GitHub's reason; requests aren't retried, as asking notifies someone. Withdrawing is REST `DELETE …/requested_reviewers`, because GraphQL can only replace the whole set, dropping anyone asked meanwhile elsewhere; dismissing a review isn't offered. Rows keep their order while open, as moving ticked ones made the next click hit someone else. Optimistic changes are reapplied over fetches started before GitHub answered, and one reviewer's changes go in order, so tick-then-untick can't land reversed.

### Markdown files can be read rendered, by GitHub's own renderer

Markdown files can toggle to Rendered: the file at the shown head, read with `git show` and rendered by GitHub's `POST /markdown` in `gfm` mode, matching github.com with no engine of our own, in the conversation's no-script template. Relative images don't load, as private repos' wouldn't anyway. `gfm` renders soft breaks as `<br>`, so the layout hides them in paragraphs, losing explicit hard breaks; `markdown` mode drops task lists and GitHub's table markup. The rendering covers the diff, keeping its scroll. Rich diff isn't attempted, as it would mean diffing two DOMs.

### The viewer's own PR descriptions are edited as markdown, starting from GitHub's copy

On the viewer's own PR, the description is edited in a plain `NSTextView` with every substitution off, as any would change the markdown sent. No preview: saving refetches to show GitHub's rendering, which a renderer of ours could contradict. The editor starts from a fresh fetch, never the stored copy, as github.com edits (uploaded images, links) would otherwise be silently undone; a failed fetch offers Retry. Line endings are normalised, as `\r\n` would read as changed. A github.com edit made while the editor is open is still overwritten; checking was left until it bites.

### The viewer's own PR shows "Self-reviewed" once every file to review is marked viewed

Glen wanted a way to mark his PR ready for others, and reviewing it himself is that moment, so once every file to review is viewed (`DISMISSED` not counting) a quiet "Self-reviewed" badge shows. It's Loupe-only knowledge: a diff records its reviewable paths beside its head, and a push clears the badge. Lists show it from the store, so an unopened PR shows nothing. It does nothing on GitHub; whether it should is left for later.

### Who could review is fetched once a run per repo, offered suggested and most recently asked first

Searching GitHub per keystroke pause meant two round trips per search, so a repo's assignable people and teams are fetched once a run, shared in memory, and filtered locally. A failed fetch isn't kept, so reopening retries; a refusal to read teams just omits them, but other failures fail the fetch. The picker orders GitHub's suggestions first, then those asked lately in the repo, then the rest, so usual colleagues are found quickly. Suggestions come from a small per-tab query rather than the conversation query, refetched on every change, or the lists' fragment, which every search pays for. Each request GitHub accepts is appended to a `reviewRequest` table untied to `pullRequest`, so history outlives PRs; with no history, reviewers on the viewer's stored PRs count as used at that PR's last update.

### Grammars CodeEditLanguages lacks are vendored as C targets

Protocol Buffers, common in the repos reviewed, was the first grammar vendored as its own C target: upstream's generated parser unmodified, with its query as a resource. Generated parsers are plain C with no build step, avoiding the separate manifests "Grammars come from CodeEditLanguages" moved away from. Each is pinned to a tag or nvim-treesitter's commit and refreshed by its `Scripts/update-tree-sitter-*.sh`, which prints the parser ABI to check against the runtime. No injections run, so embedded languages stay plain.

- Proto: coder3101's, maintained and nvim-treesitter's, over stale alternatives.
- HCL, for Terraform: tree-sitter-grammars', with nvim-treesitter's query since it ships none; Helix's leans on `#match?` lists and is MPL-licensed.
- GraphQL: bkegley's, untouched since 2021, at ABI 13, the oldest the runtime accepts.
- SCSS: P233's, whose query covers CSS. tree-sitter-grammars' misread common SCSS. P233's reads declarations outside a rule as selectors, so a hunk side starting inside a rule is also tried wrapped in `&{`.
- Makefile: tree-sitter-grammars'. `.d` maps to it, suiting compiler-written dependency files.
- Go templates: ngalaiko's, with its own query, as nvim-treesitter's `@variable.member` fields stay plain here for HCL's sake. Only actions are coloured, as the surrounding language is unknown.
- Handlebars: Ember's tree-sitter-glimmer, with its own query, as nvim-treesitter's uses `#lua-match?`, which SwiftTreeSitter doesn't evaluate. It lacks partials and triple-stashes; bennypowers/tree-sitter-handlebars handles them but not the HTML, if partials prove common. `.hb` is overridden from Linguist's Harbour to Handlebars.

### Hidden context is expanded from the checkout, with GitHub's arrows

Hunk headers carry GitHub's expand arrows, as gutter characters copies leave out. Lines come from the file at the shown head, read once with `git show`, rather than re-diffing with more context: lines outside hunks are the same on both sides, so a pure function on the parsed diff gives both line numbers, testable against `git diff -U`. Revealed lines are dropped when the diff is produced again, as what they surrounded may have moved. The clicked row holds still so repeated clicks reveal more.

### The file list marks a viewed file with a tick before its counts, not a checkbox

Rows have no reviewed checkbox, as a hover control in a selectable list row read as odd. A viewed file shows a tick before its counts, in a slot kept empty otherwise so marking doesn't shift the row, where it reads as another fact about the file. Files keep a leading space the width of a folder's chevron, as without it a file sat left of its parent's symbol and read as its sibling. Directory rows aren't selectable, as the arrow keys stopped on them, leaving "No file selected".

### Generated code is also told by its first lines, as Linguist does

Linguist's `generated.rb` decides "generated" mostly from content, such as a `.pb.go`'s `// Code generated … DO NOT EDIT.` line, which path rules miss. Every rule that reads only a file's first lines is ported unchanged; rules needing the whole file or its end aren't, as they'd mean reading large files for little, and path-only rules aren't taken. Linguist has no Swift rule, so `.pb.swift` stays in review, as on github.com. Content is read from git at the shown head, never the working tree, in one `git cat-file --batch`, only for paths not already decided; a `linguist-generated` attribute still wins.

### Review threads show inline in the whole PR's diff, as native views over reserved rows

Threads show under the line they end on, by GitHub's `line` and `diffSide`; outdated ones, file-level ones and those on unshown lines go under "Not on the current diff" with their hunk, so nothing is lost. They only show on "All changes", as a single commit's diff numbers lines differently and could misplace them.

The diff stays one `NSTextView`. Each thread block gets an empty row sized to it, tagged as gutter so copies skip it, with an `NSHostingView` laid over as a subview, so lazy layout, wrapping, find and copy are untouched. Rejected: TextKit 2 attachment views, as the view is TextKit 1 for its row painting; and a text view per hunk, which breaks selection across hunks. Gotcha: placing a block lays out the text above it, so a thread near a huge file's end costs a full layout. Bodies are `bodyHTML` read natively into SwiftUI `Text`; a web view per comment is heavy, and `NSAttributedString`'s HTML import runs WebKit on the main thread and fetches images.

### Replies post at once over REST, and resolving shows before GitHub agrees

Replies post at once, like github.com's "Add single comment", not into a pending review, via REST's replies endpoint, as GraphQL's `addPullRequestReviewThreadReply` doesn't document whether it posts at once or joins a pending review; REST's behaviour while one exists is untested. Resolve and unresolve follow GitHub's permissions, show at once and are put back if refused. Afterwards only the review threads are refetched, in one query rather than the paged timeline.

### New comments start from a "+" in the gutter, on a line or a selected range, wherever GitHub can place the lines

Hovering a row shows a "+" in its gutter, as on github.com, placed from a tracking area so it costs nothing until the pointer moves. Unchanged and revealed lines take comments on the new side; GitHub doesn't document whether REST accepts a `line` outside hunks, so it's tried and a refusal shows. Comments post over REST, as GraphQL's `addPullRequestReviewThread` adds to a pending review, with the shown diff's head as `commit_id`, since the line numbers are that diff's. One new comment is open at a time, and one with text is never moved unasked.

One commit's changes take comments too, with that commit as `commit_id`. GitHub's line numbering on older commits is undocumented, but a new-side line is the same either way; deleted lines are numbered in the base, so they take comments only on a commit whose parent is the merge base. Changes since an earlier head comment as a commit's when exactly one commit, otherwise as the whole PR's, with no comments on deleted lines; changes not ending at the head take none. Threads show on a commit's changes when their `originalCommit` is that commit.

Ranges are picked by dragging from the "+" or gutter, as on github.com; the "+" hands the drag to the text view and stays shown, as a hidden view loses a drag it started. GitHub doesn't document a range's rules, so a range stays within one hunk with start before end, and the drag is clamped by the same check so the tint never shows more than the comment gets. The "+", threads and cards are added to the text view's accessibility children, which it leaves out, so VoiceOver and the UI suite reach them.

### The viewer's own PRs can be merged from the header, with merge commits only

On a PR the viewer wrote, the header has a Merge button while it's open; on anyone else's the place is kept for review controls. It only makes merge commits, as the user never wants squash or rebase, so there's no method picker and a repo that forbids merge commits simply refuses with GitHub's message. Mergeability is GitHub's own `mergeStateStatus` rather than worked out here from checks, reviews and conflicts, since only GitHub knows the branch protection, required checks and hooks, and recomputing would drift from github.com; it's fetched in the lookup by id that already gets checks, so it costs no extra request. The button is enabled only for a clean, hooked or unstable state with an `APPROVED` review decision, as only approved PRs are merged from here; otherwise it's disabled with the first reason that applies. GitHub answers `BLOCKED` for a draft (`DRAFT` is deprecated), so drafts are told by `isDraft`. A disabled button loses its tint, so the red is carried by a symbol beside the reason. The merge passes `expectedHeadOid` from the last lookup, so a push between lookup and click is refused rather than merged unseen. The head branch isn't deleted; GitHub's "Automatically delete head branches" setting does that where a repo wants it.

### The header is three sections: info, merge, reviews, with the title on one line

The header is one row: info at the left, the Merge button at a fixed place about 70% across, reviewers at the right, kept by a custom `Layout` so the button doesn't move with the title or the reviewers (unless they'd overlap it). The title is one line, truncated and shown whole on hover, so the header's height, and the diff below, don't shift between PRs. A blocked reason or refusal sits beneath the button, within the height two rows of reviewers already give.

### The header names the failed checks beside the glyph

When checks have failed, the header lists the failed checks' names after the cross, since the cross alone doesn't say which job to look at; it truncates first in a narrow row and the popover keeps the full list. Names drop their integration's prefix, and Codecov's checks are left out, as Glen never acts on coverage failures from the header. List rows keep the bare glyph.

### A hunk is parsed led by the line its header names

Parsed alone, a hunk starting inside a declaration (a TypeScript type's members, a Go struct's fields) reads as broken code and loses most of its colours. Git's hunk header names the nearest declaration line, so each side is parsed with that line in front, not shown. That line may have closed before the hunk, so the first lines are parsed both ways and the side is parsed whichever way colours more, ties to the header's line. A header line git cut short at its 80-byte limit is never used, as half a signature makes what follows parse as parameters. Across recent hunks this gained colour without losing any correct colour, at a small highlighting cost. Parsing the whole file from the checkout would also fix hunks inside multi-line strings, which the header can't (tree-sitter can't make an unterminated template string), but needs both versions read before first paint, so it's left for now.

### The request-review control is a button the size of Merge

Requesting a review is a bordered "Reviewers" button the size of Merge and level with it, at the header's right end. As a small borderless glyph it read as decoration and sat out of line with Merge. The reviewer rows stay caption-sized to its left.

### Codecov's coverage failures don't make a PR's checks fail

Codecov alone made most PRs' rollups fail: its project check fails on tiny coverage drifts nobody acts on, and its patch target is set too high in these repos. So a failed `codecov/project` is tolerated, and so is a failed `codecov/patch` while the diff coverage leading its description is at least 70%, Glen's threshold for a diff worth a look; a patch check whose description doesn't parse, and Codecov's other checks, still fail. When every failing check is tolerated, the state is pending if anything is pending, else passed; a failure with no failing check fetched to explain it stays failed. The rule is one function in `LoupeModel`, applied when the store builds a summary, so the glyphs, failed names, popover and merge reason agree. The store keeps GitHub's rollup as given, so the rule can change without a migration. The popover still lists tolerated failures, greyed, and notes them as ignored. `mergeStateStatus` is GitHub's and untouched, so a `BLOCKED` PR with only tolerated failures reads "Blocked by branch protection" rather than "Checks failing".

### Revealed lines can all be hidden again from the file's header

While a file has revealed lines, its header shows a button that hides them all, for the changes shown (whole PR or one commit, each keeping its own); it's absent otherwise. Hiding one gap at a time isn't offered: GitHub doesn't either, and once gaps have merged hunks there's no clean step back. When the diff is redrawn without an arrow click, the first code row in view holds still rather than the scroll offset, so hiding lines above doesn't move what's being read.

### Middle-clicking a row starts a comment on it; double-click selects a word

A middle click anywhere on a commentable row starts a comment, as the "+" does, so the reviewer needn't aim at a small target; it uses the same row lookup as the "+" so they can't disagree. Double-click was rejected because it should select a word as in any text view; taking it meant copying a word needed a drag.

### A draft offers "Ready for review" in place of Merge

On the viewer's own open draft, the merge slot is a "Ready for review" button, GitHub's wording, whatever its reviews, checks or conflicts, as github.com offers it on any draft. A disabled Merge reading "Draft" would only repeat the Draft badge, while leaving draft is the useful next step. It runs at once without confirmation, since a PR can be turned back into a draft, then looks the PR up again by id, as GitHub's `BLOCKED` no longer applies, and the button becomes Merge with whatever reason then holds.

### The file list is a tree of directories, as on github.com

The sidebar's files are a tree like github.com's, with single-child directory chains collapsed into one row, subdirectories before files, sorted case-insensitively with numbers by value. The flat list repeated long paths under every file; a tree shows them once and lets each file's counts line up at the trailing end. Directories can't be selected, so arrow keys move between files; folds are remembered while the PR's view lives. The vendored/generated section is its own tree, so generated files still sit under their directories. "Next file not viewed" and the opening file follow the tree's order, not git's, which sorts `a/b.txt` before `a/c/d.txt` where the tree does the opposite.

### Homebrew's git is preferred to Apple's

Loupe runs the first runnable of Homebrew's git (Apple silicon, then Intel prefix) and `/usr/bin/git`, chosen once and logged with its version. Apple's git lags upstream; Homebrew's is the one Glen's shell runs, so diffs match the terminal and newer flags are available. Both read the same global config and credential helpers. `PATH` isn't consulted, as a Finder- or Dock-launched app doesn't get the shell's, and running a login shell to recover it would be slow and fragile. `LOUPE_GIT` overrides, for testing. Homebrew's git has `check-attr --source`, but the throwaway-index reading of `.gitattributes` stays so both gits behave alike.

### Links to PRs open them in the app, from inside it or from other apps

PRs reference each other constantly and reach reviewers as links in Slack and mail, and following one out to the browser leaves the review behind. So a github.com PR link, clicked inside Loupe or arriving from another app, opens (or shows) that PR's tab; every other link, and ⌘-click or middle click on a PR link, goes to the browser. Loupe declares a `loupe` scheme and `https` at the `Alternate` handler rank, but never asks to be default browser, which would put the whole web in an app that can only pass it on; a link router such as Finicky or Velja sends PR links here. A `loupe:` link is a GitHub link with its scheme swapped, or a short `loupe:///owner/repo/pull/N`. Links arriving during launch wait until the window is restored.

A PR not already known gets its tab at once from the link alone, with a spinner, so a click from Slack visibly lands; once GitHub answers it becomes the real tab, stored with its tab in one write so a list refresh can't drop it as unlisted first, and forgotten when closed. If the lookup fails the tab stays with the reason, Retry, Open on GitHub and Close, as a tab vanishing into the browser would be more surprising. The pending tab isn't stored, as there's no PR id until GitHub answers, so quitting mid-lookup loses the link, which is rare and cheap to click again.

### A PR waiting on review says so in GitHub's attention colour, naming who's been asked

A PR waiting on review has an amber badge in Primer's attention colour, as plain text read as information rather than what blocks the merge: "Review requested: …" naming users and teams, or "Review required" when nobody has been asked, the case worth acting on. Pending requests are named even where reviews aren't required. "Approved" and "Changes requested" stay as coloured text, being outcomes rather than something owed. To review leaves the badge out, as every row there waits on the viewer. Reviewers come from the to-review check by id, not the searches: Mine's search already ran close to GitHub's time limit, and adding review requests pushed a page over it.

### Quiet PRs are hidden from the lists after a month, behind a caption that lists them

Review requests unanswered for over a month, and verdict-kept or own PRs with no activity for that long, are hidden from the lists behind a caption that reveals them for the session. They're hidden when the list is read, not removed from the store, so tabs, links and ⌘F still find them, and fresh activity brings them back. A request's age is when the viewer was last asked, from the newest `ReviewRequestedEvent` naming them (any team's counts, as membership isn't cheaply known), falling back to the PR's update time; other rows use `updatedAt`, the clock TODO mode's quiet sections use, so they agree. There's no condition on review state, as a PR nobody has touched in a month is abandoned whatever its state. GitHub's lists never prune, so they had piled up with year-old requests and long-abandoned PRs. Two weeks hid requests that were merely slow; three months suited hiding as out of reach, but with the caption a click away a month is cheap.

### ⌘1 shows the lists

⌘1 shows the lists, ⌘2–⌘8 the PR tabs and ⌘9 the last item, because the lists are the strip's first item and browsers number tabs by position. ⌘T was rejected as it means "new tab" everywhere else, and ⌘§ ("tab 0" on the UK layout) didn't work well in practice.

### A PR's toolbar can copy its GitHub link

The PR toolbar has "Copy Link" (⇧⌘C), putting the URL on the pasteboard as text and URL so it pastes as a link in Slack and as text in a terminal; sharing a PR is the common reason to want its link, and the browser detour leaves the review. The key belongs to the toolbar button, like "Open on GitHub", so it works only while a PR tab is shown.

### Reviews are submitted as on github.com, from a pending review that's listed and pruned from the header

The flow is GitHub's own: comments go into the viewer's private pending review until it's submitted with a summary and verdict. The mutations' inputs are from introspection and weren't run live. The pending review is fetched alongside the review threads and stored, so the header knows of it at once on next launch. Pending comments show in place with a "Pending" badge but without Reply or Resolve: GitHub claims they can be replied to, but how that would sit beside an unsubmitted comment is untried, and nobody else can see the thread yet. Being the viewer's own, they show on the diff being read even while new commits wait for a reload. A refused addition refetches anyway, so a review started on github.com since is known; GitHub allows one pending review per viewer per PR, so the stale case is refused rather than doubled.

Each pending comment can be deleted after asking, since its text can't be got back. GitHub keeps a review emptied this way, which would still show as pending, so Loupe deletes it too unless it has a summary saved on GitHub. Editing pending comments isn't offered here, as threads carry only GitHub's HTML, not markdown. The header's "N pending comments" opens a popover listing them in diff order, each jumping to its thread and deletable, with a discard-review button, so a review can be pruned from one place.

### A new comment posts at once or starts a review on any PR; ⌘↩ and ⌘⇧↩ send its two buttons

The comment box has github.com's two buttons, "Add single comment" and "Start a review"; once a review is pending only "Add review comment" remains, as GitHub's REST refuses a single comment while one is pending. Replies still post at once. ⌘↩ sends the prominent button and ⌘⇧↩ the second; unlike github.com, whose green button is always the review's, the prominent button stays the single comment until a review exists, because a native default button is what Return sends and the two should agree.

Any PR takes a pending review, the viewer's own or merged or closed ones included, so `canStartReview` gates pending comments and submitting, and `canReview` (someone else's open PR) gates Approve and Request changes. GitHub lets an author batch comments into a `COMMENT` review, refusing only verdicts, and batching avoids notifying reviewers comment by comment; a merged PR takes one too (tried live). Verdicts on merged or closed PRs aren't offered: there's nothing left to decide, and trying it would post a visible review. Where verdicts aren't offered, a pending review's controls sit under the Reviewers button, as a row beside Merge or the reviewers would push Merge or squeeze the title; disabled verdict buttons aren't shown there, being dead controls. With nothing pending nothing is added, as a lone summary is a PR comment.

A comment on a single commit line can also join a review, as github.com's commit view allows, and must, since a reviewer with a review pending couldn't otherwise comment on a commit at all. `addPullRequestReviewThread` takes no commit, so this uses `addPullRequestReviewComment`, deprecated but working, starting an empty review on the head first if needed (a head review holds comments on other commits). It places comments by `position` in GitHub's own diff, which can differ from git's, so the position is counted from REST's compare of merge base and commit, and a line that diff lacks is refused rather than guessed. It takes no range, so a multi-line commit comment can't join a review and is blocked while one is pending. REST refusals include GitHub's `errors` detail.

### A PR looked up on its own joins the lists it belongs in at once

A PR looked up by number or id is put straight into Mine or To review if its data says it belongs there, by the same rule the to-review check uses, rather than waiting up to three minutes for the searches, which only key on author and requested reviewers that the lookup already knows. The lookup fetches review requests and events in the same request. Closed or merged PRs join neither, as the full loads only ask for open ones. Nothing is removed this way. A refresh doesn't undo the addition: incremental refreshes only add and update, and a full load's search covers every open PR in the list; a request of a team the viewer isn't in, which the search never shows, stays because the to-review check keeps any team's request.

### Showing a PR checks it on GitHub straight away, its threads and pending review included

Whenever a PR's tab becomes shown, or the app comes back to the front with one shown, it's looked up by id with its checks and merge state. A reviewer returning wants the merge box current, and GitHub doesn't count a merge-state change as an update, so no notification would bring it. The same check fetches threads and the pending review, since a pending review doesn't change `updatedAt` and someone starting a review in the browser expects to find it here; it's skipped when a reload or conversation fetch will bring them anyway. It waits briefly for the selection to settle and skips a PR checked within the last few seconds, so flicking between tabs or apps doesn't hammer GitHub. Failures are logged.

### The file tree steps in 12pt a level, drawn by Loupe rather than the list's outline

The tree used `DisclosureGroup`s, whose outline indent spent the narrow sidebar on whitespace and cut long names short. It's now flat rows stepped in about as github.com does, with directories drawing their own small chevron in a slot the width of a file's tick, so folder and document symbols line up. Clicking a directory row toggles it; directories still can't be selected.

### Verdicts are one click from the header; the summary is written apart from them

On anyone else's open PR the header has "Request changes", "Submit" (GitHub's `COMMENT`) and "Approve", each submitting at once with the summary so far. GitHub's rules apply: Submit and Request changes need a summary or pending comments. The summary is written in a separate "Summary…" popover that submits nothing; if never opened, an existing pending review's summary is sent, so a one-click verdict doesn't wipe it. The old popover with a radio group made approving three steps, while most reviews here are a verdict with little summary. It's "Summary…" not "Comment" because github.com calls the `COMMENT` verdict "Comment", which would read as a fourth way to submit. No confirmation, as on github.com, and no key, as ⌘↩ belongs to the comment box.

### Loading keeps what's on screen, dimmed, until its replacement is ready

A PR's first load shows one quiet wait with a spinner naming the current step, in both pane and sidebar; text was chosen over a skeleton because the files' number and shape aren't known, and a skeleton would jump. Once a diff is shown nothing blanks it: a reload or commit pick keeps the old diff until the new one is ready and swaps them together, a later pick overtaking an earlier one, so everything reading the shown changes (threads, anchors, revealed context) keeps describing what's on screen. Meanwhile the content is veiled and takes no clicks. The veil appears after a short delay, so quick work doesn't flicker, and lifts at once. It's a half-opaque overlay rather than `opacity`, since AppKit-backed lists fade layer by layer and rows showed through their footer. Threads stay placed for the shown diff during a reload, as the new head's lines could misplace them.

### A thread is replied to where it's read, in a popover by it, and links to its place in the diff

"Reply…" on a thread in the conversation opens a popover by it with the same composer as the diff, staying on the conversation rather than sending the reader to the diff and back for each thread. Esc keeps the draft on the thread; Cancel asks before dropping it. Resolve acts at once. Each thread's place and "Show in diff" open it in the whole PR's diff, carrying any draft, resetting the commit picker, and scrolling it to a third of the way down as github.com does; a thread the diff can't show says so. The page runs no script of its own, so controls are `loupe-thread://` links caught by the navigation delegate; the app locates the thread by a `data-thread-id` in its own script world to anchor the `NSPopover`, falling back to a sheet.

### Loupe marks the GitHub links it sends to the browser with `via=loupe`

A link router matches only on URL, so it caught Loupe's own "Open on GitHub" and ⌘-clicked links and sent them straight back, and an unopenable PR link could bounce forever. Every link Loupe sends to the browser goes through one function that adds `via=loupe` to github.com URLs (before any `#` anchor), so a router can let them through; GitHub ignores it. Finicky can't strip it, as its rewrites run before handlers and the PR rule would match again. A marked link given back to Loupe still opens its PR.

### "Open in GoLand" checks the PR's branch out in the checkout, the one exception to leaving it alone

Reviewing sometimes needs an IDE, so a header button ("Open in GoLand" for a Go module, else VS Code) checks the PR's branch out in the diff's checkout and opens it. It's the only place Loupe changes a checkout, and only on click. It refuses a dirty checkout (untracked files included) or one mid-merge, rebase, etc., and never stashes, resets or discards. Forks are detected with one `git ls-remote` rather than a fork flag, which would need a GraphQL field, migration and fixtures: if the branch is on the remote at the PR's head it's fetched and switched to, else the PR ref becomes a local `pr-<N>` tracking nothing (covering forks, same-named branches and deleted branches). An existing local branch is fast-forwarded with `merge --ff-only`, overriding `merge.ff=false`; one with its own commits is left alone, and the alert says so.

### Reactions show as on github.com and change at once, put back if GitHub refuses

Reactions are fetched on the description, comments, reviews and thread comments and stored per subject. In the conversation, pills and an emoji picker are a `<details>` of `loupe-reaction://` links, as the page runs no script; on the diff they're native. A review with no summary takes none, having nothing shown to react to, and pending items take none until submitted. A change applies at once everywhere and is then sent (mutations from introspection, never run live), undone if refused. Quick double clicks send both without waiting; GitHub normally applies them in order, and the next fetch corrects any mismatch.

### A merged or closed PR says when, where the merge button was

Once a PR isn't open, the merge slot shows "Merged" or "Closed" with when, on anyone's PR, since when it landed matters to reviewers too. Within a week it's relative, which reads at a glance; beyond that a date, as "4 weeks ago" is too vague to place. Who merged it isn't fetched, so isn't shown.

### The viewer's comments and review changes show at once, before GitHub answers

The viewer's replies, comments, resolves, deletions, discards and submissions change the conversation, threads and store immediately, with a provisional copy marked "Sending…", rather than waiting for GitHub and a refetch. Each mutation asks GitHub for what it made (REST's `full` media type adds `body_html`), which replaces the provisional copy. A refusal undoes exactly that change and reopens the draft with the reason, quoting it rather than losing it if a new draft has been started. Fetches that started before GitHub answered can't undo or double a change: the tab reapplies it over them, skipping it where GitHub's copy already has it by id. A second comment into a review still being started waits for it, as GitHub would refuse a second review. The sending flag is stored, so a comment in flight at quit shows as sending until the next fetch settles it. Only the description editor waits, as its rendering is GitHub's markdown.

### The header says when GitHub is being checked for the PR's changes

A mini spinner after the header's "updated …" shows while GitHub is asked for anything that will update this PR: a lists refresh including it, a lookup by id, or a conversation fetch. It's one flag fed by a per-PR count of lookups, so overlapping checks don't clear it early. It doesn't spin for git work, the viewer's own writes, or the reviewer picker, which have their own indicators. It's delayed so quick answers don't flicker, takes no width while hidden, and is the caption's last item so nothing moves.

### An npm lockfile shows its package changes, still among the hidden files

`package-lock.json` and `npm-shrinkwrap.json` show the packages added, removed, updated and moved instead of a JSON diff that for a bump is thousands of lines saying little. The model is ported from `diff-package-lock`; unlike it, a v1 lockfile's nested deps are keyed by install path, so v1 compares with v2 without everything showing as moved. Only versions are compared. Both versions are read with `git show` and parsed off the main actor, as lockfiles can be megabytes. A "Changes | Raw diff" toggle reaches the diff, which keeps its review threads; an unparseable version falls back to the diff. Lockfiles stay hidden rather than counting towards review, as they're derived from the reviewed manifests; making them readable in place lets a reviewer check a bump without ticking off every lockfile.

### The fixtures and docs are anonymised, so the repo can be published

The repo is published, and its fixtures were captured from private work PRs. So all captures, fixtures and docs were rewritten with one made-up organisation, each real name consistently mapped to the same made-up one, keeping ids, numbers, timestamps and shapes so tests are unchanged. The git history was rewritten the same way, keeping commits, messages and dates. Future captures must be anonymised with the same names before they're committed.

### `gh` is found as git is, and failed background checks show quietly

Launched from Finder or by a URL router, the app has launchd's `PATH` without Homebrew's, so `/usr/bin/env gh` wasn't found and every GitHub request failed. So `gh` is chosen as git is: `LOUPE_GH`, then the fixed Homebrew and system paths, and only then `PATH` via `env`, for unusual installs; the error names the places looked. The token is still held only in memory. The failure went unnoticed because screens draw from the store and git while background checks only logged, so a PR tab now shows "Couldn't check for changes: …" after "updated …" until a check succeeds. It's quiet rather than an alert, as nothing the viewer did failed and the stored PR is still worth reading, and it truncates first. Actions the viewer asks for report failures where they were asked.

### A selected file row takes the selection's foreground, as Finder's sidebar does

On the accent selection, the tree's green and red counts, tick and faded names had almost no contrast, so a selected row in a focused list in the key window draws everything in the selection's foreground, the counts and tick slightly faded. Grey selections keep normal colours, which read fine. SwiftUI's `backgroundProminence` is meant for this, but macOS's `List` doesn't set it for selected rows, so the file list sets it itself from selection, focus and `controlActiveState`; rows use `.primary` rather than hard-coded white, so a wrong guess at worst shows plain text on grey.

### The PR is commented on from the foot of its conversation, in a popover there

Plain PR comments, github.com's box at the bottom of the Conversation tab, still needed the browser. The conversation now ends with "Add a comment…" opening the thread composer in a popover there, so it's written where the conversation ends without leaving the page; the link is `loupe-comment://new`, as the page runs no script. There's no "Comment…" in the header, since its controls show only on others' PRs where "Comment" already means a review verdict. It's sent with `addComment` (from introspection, never run live) and shows at once like the viewer's other changes.

### The conversation waits natively, and a page is seen only once it's fully drawn

Loading an HTML placeholder then the real page flashed partial renders, as WebKit paints as it goes and scroll restoration came late. Now nothing loads until there's a conversation, and a native wait covers the web view, opaque, until the page has loaded images, scrolled to the reader's place and drawn a frame; a failure with nothing stored shows Try Again. A page replacing one is covered by a `takeSnapshot` of the old until the new is ready. A second hidden web view was rejected as doubling memory and breaking the popovers, first responder and kept place tied to the one view; replacing the body by script was rejected as needing markup and app state kept in step by hand.

### ⌥← and ⌥→ move by code words in comment boxes

Comments are mostly about code, written by hands used to an editor's word movement, so in every markdown box ⌥←/⌥→ (and with ⇧, extending) move by code words: runs of word characters (letters, digits, underscore) or of punctuation, skipping whitespace, which is never a stop itself. So `obj.Field` stops at the dot. No camelCase stops, as identifiers are what's being stepped over and camel stops would be wrong for snake_case and acronyms. It's ⌥ because macOS gives word movement there; ⌘ was tried, from a misstated request, and took away line ends. ⌥⌫ keeps AppKit's words. Keys are caught in `keyDown`, not by overriding `moveWordLeft:`, so custom key bindings to those actions still work.

### To review keeps what the viewer approved or asked changes of, until it's merged or closed

A PR stays in To review after the viewer approves or requests changes, until merged, closed, or the review is dismissed with no request left, because what Glen had approved and was waiting to see merged otherwise vanished. A comment alone doesn't count, as GitHub keeps the request then anyway. These rows carry a verdict chip and follow those awaiting the viewer, and the month's rule doesn't apply, as they wait on others. A team re-request doesn't move it back, as the viewer may not be in the team. `review-requested:@me` stops matching after a review, so a second search, `reviewed-by:@me -author:@me` on open PRs, feeds the list, kept to open PRs so the whole review history never comes back. Merges are found by the to-review check by id, which also fetches `latestOpinionatedReviews` and decides what stays; the list waits for it so comment-only PRs found by the search never flash up.

### The viewer's comments are edited and deleted where they're read, at once

Edit and Delete are offered only where GitHub's `viewerCanUpdate`/`viewerCanDelete` allow, including others' comments on repos the viewer administers, as github.com does. They default to false when missing, so older stored conversations offer neither until refetched. A submitted review's summary can be edited but not deleted, as GitHub only deletes pending reviews. An edit starts from the comment's markdown fetched afresh by id, since the store keeps only GitHub's rendering and it may have been edited on github.com; a failed fetch offers Retry rather than an empty box to overwrite. Line endings are normalised so an untouched comment isn't counted as changed. Saving and deleting are optimistic like the viewer's other changes, reverted with the reason if refused; deletion asks first.

### Snapshot runs are a separate app to macOS

Snapshot runs, often several at once, shared the real app's bundle id and name, so Launch Services could hand them links or `open` calls, and building one replaced the running `Loupe.app`. So `Scripts/snapshot.sh` builds a separate `LoupeSnapshot.app` with its own id and no URL types; it reads the real app's settings beneath its own defaults so snapshots look the same, and never writes them. `start.sh` quits only its own checkout's instance, by pid, and waits for it to exit.

### Every markdown box has Write and Preview, rendered by GitHub, and grows with its content up to 400pt

Every markdown box has a Write | Preview toggle, as github.com's do, with its ⌘⇧P key. Preview uses GitHub's `POST /markdown` in `gfm` mode with the repo as context, rather than a local library, so mentions, references and highlighting match the posted comment exactly with no second renderer and no new dependency; the cost is a request per text, cached on the tab. The text view stays underneath with focus, so ⌘↩ and Esc work from Preview and the cursor is kept; the cost is ⌘C can't copy from the preview. Boxes grow with their content up to 400pt, then scroll: a fixed cap rather than a window share because boxes also live in popovers, and about 25 lines keeps the commented line and buttons in view together.

### `r` quotes the text selected in a comment into a reply, written by github.com's own quote-selection

With text selected in a comment, `r` quotes it as markdown into the composer answering that comment, as github.com's quote reply does: a thread's reply, or "Add a comment…" for anything else in the conversation; a diff thread that takes no reply takes no quote. It's caught by the key monitor that steps aside while text can be typed, not a menu shortcut that would take the key from every field.

Matching github.com exactly is the point, so it uses github.com's own code, `@github/quote-selection`'s `MarkdownQuote`, vendored, with github.com's surrounding rules re-expressed from its bundled JS. Hand-written markdown from `CommentBlock` came close but not the same, and fetching each comment's markdown would be slow and still leave partial selections to match. Its output depends on browser layout, so the off-screen copy gets the styles Primer gives a signed-in github.com reader. github.com's quirks come with it and are kept: only whole elements convert, so part of a link or code span comes back plain, and list depth and quote/plain-code context are lost. On the diff, comments are SwiftUI text, so `CommentBlock` maps each character back to the comment's `bodyHTML`, and the selection is replayed in an off-screen web view with the same code. A diff selection can't cross blocks, as SwiftUI selects within one text, so such quotes only work in the conversation.

### Tooltips show after 0.4s, not macOS's default

Native tooltips otherwise wait macOS's default 1.5s, too slow beside the checks' hover popover. The app registers `NSInitialToolTipDelay` at launch, read by both AppKit's `toolTip` and SwiftUI's `.help`; it's registered rather than written, so nothing is saved to the user's defaults and a value they set still wins.

### Moving on from a commit's last file goes to the next commit

When one commit is picked and none of its files is left to review, moving on picks the next commit in the picker's order and shows its first unreviewed file, and the footer says so. Stepping through commits is the point of picking one, so ending with nowhere to go left the reviewer reopening the picker each time. A file just marked counts as reviewed in the next commit before GitHub answers, so a file both commits change isn't shown again.

### The commit picker offers what's changed since the viewer's last review and since they last opened the PR

A returning reviewer wants what's new to them, which neither the whole PR nor one commit says. So the picker offers "Since your last review" and "Since you last opened it", each diffing an earlier head the viewer saw to the current head from the checkout; threads stay on the whole PR's diff, as with one commit. The review's head is the `commit` of GitHub's `viewerLatestReview` (pending ignored, comment-only counted), not `latestReviews`, which drops a reviewer once re-requested, exactly when "since" matters. The earlier head is often force-pushed away, so it's fetched by oid from the remote (GitHub serves any commit in the repo's network) with no ref made; a head the PR was rebased from is replayed (see "The changes since a head the PR was rebased from…"). A merge of the base in since isn't told apart.

Each time a PR's diff is produced its head is recorded, apart from the diff cache so it survives the PR leaving the lists and its tab closing. A tab reads the record once when made and keeps that anchor while open, so new commits don't move it under the reader; it advances when the tab is next made. This needs no hook on closing or quitting, which a crash would skip. A restored tab never shown doesn't count as opened.

### Image files show their images, compared as on github.com

An image file shows its image instead of an empty binary diff, old and new compared in github.com's 2-up, Swipe and Onion skin modes, on a checkerboard so transparency shows, scaled down to fit but never up past one image pixel per screen pixel. Versions are read with `git cat-file` at the shown changes' base and head, so a picked commit shows its own and nothing touches branches, index or working tree; oversized files aren't read, and Git LFS pointers say so. The image is laid in as a block after the diff's (empty) rows rather than covering it as markdown rendering does, so file-level threads and the review footer still follow it. No commenting is added: github.com takes only file-level comments on images, which Loupe can't start yet.

An SVG is text, so like markdown it gets "Source | Rendered", Source first as on github.com. Rendered is drawn by `NSImage` (CoreSVG): no web view, script engine or network, so an SVG's scripts and external references can't run or load without sanitising of our own. CoreSVG supports less than a browser, so an unusual SVG may draw differently.

### Text diffs are unified only; side by side is for images

Side by side only matters to Glen for images, which already compare 2-up, so text diffs have no split view and unchanged lines take comments on the new side only. A split view was built and removed; how it worked is kept in case it's wanted.

It used the same `DiffTextView`, each row one paragraph with the sides separated by U+2028; a text container subclass halved each side's width and a layout-manager delegate lifted the right side beside the left, so sides wrapped independently while TextKit 1's non-contiguous layout kept large files fast. Rejected: `NSTextTable`, which defeats non-contiguous layout; and two text views, which stay level only by laying both out in full and split find, selection and blocks in two. Gotchas: TextKit finds the line under a point by height alone, so the layout manager had to search the side the point was on; narrow panes fell back to unified; and TextKit hangs the right side's first line like a continuation, so the container did hanging itself.

### The changes since a head the PR was rebased from are its old changes replayed onto the new base

Diffing an earlier head straight to a rebased one mixes in everything the base gained meanwhile. So the old PR's changes are applied onto the new merge-base and the entry diffs that tree to the head, showing only the author's own edits since. The replay is `git merge-tree --write-tree --merge-base=…` (git 2.40+; Loupe prefers Homebrew's), which touches no branches, index or working tree; a hand-built patch through `git apply` was rejected, as merge-tree does the same three-way merge with git's rename handling in one command. A file whose old changes conflict with the new base can't be separated, so it alone falls back to the old head's version (via an index outside the checkout) and says "Couldn't separate from rebase". A replay equal to the head's tree means the push only rebased, so the entry stays, dimmed and unpickable, as "Only rebased since, no changes".

### Objects Loupe makes are written to its own object directory, never a checkout's

merge-tree writes objects into the object database, but checkouts are shared with other tools and Loupe only ever fetches into them. So its own objects go to `~/Library/Caches/Loupe/replayed-objects` via `GIT_OBJECT_DIRECTORY`, with the checkout's objects as `GIT_ALTERNATE_OBJECT_DIRECTORIES`. Every local git run that may read a replay has Loupe's directory as an alternate; fetches never do, or a fetch could take an object there as present and leave the checkout without it. The directory is shared by all checkouts (objects are content-named) and is a cache, remade on demand; nothing prunes it yet, as replays write little.

### A force-push in the conversation offers its changes

Each force-push in the conversation with both heads known has "Show changes", a `loupe-changes://` link caught by the script-free page's web view. It picks that push's changes by the same rules as the "since" entries, up to the push's head rather than the PR's so it reads as it was, fetching either head by oid if missing. The push then has its own picker entry while the tab is open.

### The text-editing keys belong to the text that has the focus

⌘↓ in a comment marked the file reviewed, as the menu shortcut took the key before the text could. Now, wherever text has focus, keys that move through or delete text (arrows, Home/End, Page keys, delete keys with any modifiers, and ⌃-letter Emacs bindings) go to it ahead of every menu shortcut and key monitor. It's one key monitor, `TextEditingKeys`, rather than each box catching keys or each shortcut checking focus, so a new shortcut or field can't bring the problem back. Everything else goes the usual way, so ⌘↩, Esc and Tab still drive dialogs from a field. The review's plain keys stand aside while a box previews too, as it keeps focus.

### A comment on lines offers github.com's "Insert a suggestion", and suggestions show as GitHub draws them

A new comment or reply on diff lines has "Insert a suggestion" in the composer's action row (it has no toolbar) and ⌘G, github.com's key. It inserts a `suggestion` block holding the lines as the PR's diff has them, not the working tree, since that's what GitHub compares against. Deleted lines, outdated and file-level threads offer none, as on github.com. ⌘G is taken ahead of the menus, so Find Next doesn't work in such a box; finding within a draft comment is rare. Preview uses `POST /markdown`, which doesn't know the line, so a suggestion previews as a plain code block. Applying a suggestion is a mutation and isn't offered. GitHub's `bodyHTML` gives a suggestion as a table, which the native comment parser misread, so it has a suggestion block of its own, drawn like the diff.

### The viewer's own verdict shows in the merge slot, saying whether the PR has changed since

After approving, the tab didn't show it was approved or whether anything was pushed since. On someone else's open PR where the viewer approved or requested changes, the header's middle slot (Merge's place on their own PRs) says so, with when and whether the PR has moved on: "no changes since", "N commits since" or "changed since". The Approve button reads "Approved" while the head is the approved commit, but nothing is disabled: it still approves again. Commits are counted only when the diff is of the head and includes the approved commit; otherwise it says "changed since" rather than risk a wrong count or run git just for it. Approving from Loupe shows at once, is put back if GitHub refuses, and updates the list's row, dropping the viewer's request as GitHub does. In To review the chip reads "You approved"/"You requested changes", since beside GitHub's verdict wording it read as the PR's overall state.

### The conversation's "N ago" times keep current in the page, from a script in the app's own world

Relative times were worded once, so an open tab said "3 minutes ago" for hours, and reloading would lose the reader's place, selection and open `<details>`. So each is a `<time>` with its ISO `datetime`, reworded in place each minute by a `WKUserScript` in `.defaultClient`, the app's own content world; the page still allows no script of its own, and nothing in `bodyHTML` can reach the app's world. A Swift ticker pushing strings would keep one formatter, but Glen chose the in-page script as simpler, needing no visibility tracking or round trips. The cost is a second implementation of the wording, a port of `Date.RelativeFormatStyle`, which a test compares with Swift's across a wide range of offsets so they can't drift unnoticed. In the native UI each relative label has its own `TimelineView(.everyMinute)`: one round the whole lists never reached the rows, as SwiftUI skips views whose inputs haven't changed.

### Stacked PRs follow GitHub's own stacks and branch chains, and only a stack's bottom PR can be merged

A PR is stacked on the open PR whose head branch is its base, in the same repo. GitHub's own stacked PRs ([About stacked PRs](https://docs.github.com/en/pull-requests/get-started/about-stacked-prs)), which Glen's team uses, are in GraphQL as `PullRequest.stack`; a GitHub stack is one line, agrees with the branches, keeps merged members, and retargets the next PR onto the base when one merges and its branch is deleted. Branch chains GitHub hasn't linked count too. After each refresh one lookup fetches stacked PRs' members and parents, kept while relevant, so someone else's PR at the bottom of a stack under review is there without being listed. The header gets a stack line, bottom first as GitHub's map reads; in the lists a stack's members come together, stepped in, each saying "on #N".

Merging mid-stack in GitHub also merges every PR below, and Glen asked that Loupe never offer a merge that takes other PRs with it, rather than confirm one. So only a stack's bottom open PR can be merged; others get a disabled Merge, "Merge #N first", saying why, and the model refuses too. `mergePullRequest` refuses a PR in a GitHub stack, so a stack's bottom is merged with REST's `merge-async` (a direct merge, not the queue) with `sha` set so GitHub cancels if the head moved. Just before sending, the stack is looked up afresh and the merge refused if an unseen PR appears below, so it never takes more than the viewer saw. A 409 means one is under way, which is followed instead.

A merged or closed PR in a GitHub stack shows every known member, merged ones included, so the line isn't lost just when a reviewer looks to what's next; an open PR's line leaves merged members out. This works for GitHub stacks only, as a branch chain can't be rebuilt once GitHub retargets, and an open tab's stack is stored with all its members to keep it whole.

### To review marks what the viewer has reviewed, and what's been updated since

Glen asked for To review's rows to say which he'd reviewed, and something different once updated in response. The verdict chip now shows on any reviewed row ("You commented" in grey, as it's no verdict), adding "· updated" once the PR's been updated since; one chip rather than two, which would crowd the row. "Updated" is anything pushed since the viewer's latest review of any kind, or a request of them by name since (the author asking them to look again); a team request doesn't count, as the viewer may not be in it. The check asks for `viewerLatestReview` (`latestReviews` omitted a comment-only review) and recent commits and force-pushes, storing what's on top of the reviewed commit on the row, which has no commit list. A commit's `committedDate` stands in for push time, which a rebase can leave earlier.

### The lists have a TODO mode: one list of what to do next, in sections, placing the viewer's PRs by their review state

Glen asked for a view saying what to do next. A "Lists | TODO" switch swaps the columns for one sectioned list of open PRs, each badged with why it's there. Review comes first: PRs awaiting the viewer, re-requested, or pushed to since their review; one with a standing verdict that hasn't moved waits on others, so it's left out. It's ordered by when the viewer was first asked, oldest first, so a re-request, nearer done, goes ahead of a new request, as Glen asked.

Yours holds the viewer's own PRs that need them, in steps by what reviewers make of them, nearest done first: ready to merge; approved but waiting; approved but conflicting or failing; changes requested with nothing pushed; needing reviewers; then drafts. Glen didn't want failing checks or conflicts to raise an unapproved PR's priority, so they show as red badges without placing it. Waiting on others, folded, holds PRs waiting on reviewers, including unapproved ones with running or failing checks; an approved PR's running checks are the last step to merging, so it's in Yours. A stack of the viewer's PRs is one row ranked by its lowest listed PR; in Review it isn't folded, as each member needs its own review.

### TODO mode keeps the viewer's quiet PRs apart, by how long they've been quiet

With many of Glen's PRs years old, ranking by nearness to done put old PRs above recent ones, so at his request they're banded: Yours and Waiting hold only PRs active within the month that already hides stale requests, then "Over a month" and "Over 6 months". Each older band is ordered as Yours then those waiting on others, so nothing goes missing without an extra fold per band. Over a month starts open, as still worth a look; Over 6 months starts folded. Review is unchanged, as stale requests already stay out.

### TODO mode's rows take half the window, centred, and a stack's control is on its title line

Glen found TODO's one column too wide to read across. Rows take half the list's width, centred, with a minimum for small windows. The cap is the list's horizontal safe area, so the scroll view still spans and scrolls from anywhere in the window. "+N stacked" had its own column, pushing that row's time out of line; it's now a disclosure on the title line.

### TODO mode puts the viewer's more self-reviewed PRs first within each step, and rows show part-way self-reviews

Glen asked for TODO to count self-review, partial included: within each step of the viewer's own PRs, a larger share of files viewed comes first, counted as for the "Self-reviewed" badge, only for a diff of the current head. Self-review doesn't move a PR between steps: the steps say what reviewers make of it, which only others can change, and lifting it would put the author's tidying ahead of a reviewer waiting on them. Rows show part-way progress as a grey "Self-reviewed 3 of 8" badge.

### Links to a comment, thread, file or commit land on it

Most links reviewers send are to a comment, and opening the PR at its top leaves them to find it. So a PR link, clicked in Loupe or from another app, lands on what it names: comments and reviews in the conversation; thread comments in the diff as "Show in diff" does, or in the conversation when the diff has no line for the thread, where it reads in context; files and commits in the files pane, with `#diff-<hash>` (the path's SHA-256) selecting a file. The conversation page runs no script of its own, so the app scrolls and outlines the target from its own script world. GitHub's links name REST database ids, so comments are stored with their `databaseId` and matched locally, with no lookup per link. A landing waits for a needed fetch but gives up if another starts or the viewer moves section, so a slow fetch never drags them back.

### CI's visual review report shows in the PR, from its diff-book comment

polecat's CI posts, and edits each run, a comment marked `<!-- diff-book-review -->` summarising visual differences with a link to an interactive report among the job's artifacts. Loupe shows a "Visual changes N" badge and a "Visual review" row that shows the report. The parse keys on the marker and links, so unreadable wording loses counts, never the report. The marker is an HTML comment, which `bodyHTML` drops, so comments' markdown `body` is fetched too. Unlike every other web view in Loupe, the report's runs scripts, being someone else's interactive page, so it loads only the artifact host, sends other pages to the browser, and keeps no cookies or storage.

### The report's files are fetched as the page asks for them, with the `circleci` CLI's own token, falling back to the CLI downloading the whole job

For a private project the report 404s without a CircleCI session. Signing in inside the view would mean letting CircleCI's and GitHub's sign-in pages in and keeping their cookies, and Glen found a separate login annoying, so Loupe borrows the `circleci` CLI's sign-in, as it does `gh`'s. Downloading the whole job takes minutes for a report needing a tiny fraction of the files, so files are fetched one by one as the page asks.

The CLI can't print its token, so, at Glen's request and until it can (he's asked upstream), `Scripts/circleci-token` reads it where the CLI keeps it, following its source: env vars, else the login keychain (where `circleci auth login` puts it; reading only the config file missed it), else the config file. There's no refresh token, so a rejected token needs `circleci auth login` again; the token is held in memory only and re-read once on a 401/403. `LOUPE_CIRCLECI_TOKEN_COMMAND` overrides the script for tests.

The page loads through a `loupe-artifact://` scheme handler answering every request, so the token never enters the page, its URLs or WebKit's storage. A `file:` URL wouldn't do: the report loads data and Storybook frames, which WebKit restricts for file URLs, and the handler can refuse anything outside the job, `..` included. Loupe follows redirects itself, https only, sending the token only to CircleCI's domains. Artifacts never change, so files are cached per job in `~/Library/Caches/Loupe/artifacts`, pruned after a month unopened. With no token, the CLI downloads the whole job with its own sign-in, found as `gh` is since a Finder-launched app has launchd's `PATH`; it writes to a `.partial-` directory renamed into place only on a clean, complete exit, so an interrupted download is never served.

### Whitespace changes can be hidden per PR, as github.com's "Hide whitespace"

A reindented block buries the change that matters. Loupe offers github.com's "Hide whitespace" per PR tab, off as each opens and not remembered, as Glen judged its use depends on the PR; so it isn't a View setting like Wrap Lines. Its shortcut avoids keys near ⌘W, as ⌥⌘W closes every tab. The diff is `git diff -w`, which ignores a space added between words where `--ignore-space-change` wouldn't; GitHub doesn't say which it uses, so this isn't confirmed. git omits whitespace-only files, so the file list comes from the normal diff, always made too, and such files stay listed saying "Whitespace-only changes", as on github.com.

Unlike github.com, line counts follow the setting, as counting a reindented block overstates what's left to read. Comments stay on: a `-w` diff numbers lines as in the file and shows unchanged lines as the head has them, so threads land under the same rows, and each hunk lies within one real hunk, so any picked range is one GitHub accepts. The control is a pilcrow toggle, Glen's choice over ↵; a bare space glyph read as an underscore, and a checkbox was clearer but took header space. It's styled by hand, as the system toggle's on state was hard to tell from off in an inactive window.

### Inline code in native comment bodies sits on GitHub's rounded pill

Native comments draw inline code on a rounded pill, as github.com does. The padding is kerning, not added characters, so a selection's text still matches the block's, which quoting relies on. SwiftUI exposes line runs only to a `TextRenderer` (macOS 15), which AppKit-drawn selectable text skips, so the pills are drawn by the same text laid out again behind it, unselectable; macOS 14 gets a flat background.

### A repo with no checkout says so in the sidebar, and can be cloned from there

A missing checkout was said only in the files pane, behind the Conversation tab PRs open on, so such a PR read as having no commits. The sidebar now says "No local checkout" and offers Clone, with "Locate Checkout…" beside it. Cloning is a new exception to Loupe only reading checkouts (see "Diffs come from local checkouts only"): it makes a new directory but never touches an existing one. It goes under the search root named after the repo's owner, else the last root, where Glen's checkouts of others' repos are, so the same search finds it; it clones `https://github.com/<owner>/<name>`, the form Glen's `origin`s use, so it authenticates as they do. It clones into a hidden sibling renamed into place on success, so failure or Cancel leaves nothing, and never clones over an existing directory. Clone state belongs to the repo, so tabs share one clone; the list's row menu offers only "Locate Checkout…", as a clone there would have nowhere to show progress.

### ⌘F searches the lists from a field in their toolbar, and finds in a PR's diff

Glen asked for ⌘F to search the Pull Requests tab in both modes. There was no Find item, so ⌘F did nothing; now on the lists it opens a toolbar search field, and in a PR's tab it shows the focused view's find bar. It's an `NSSearchField`, not SwiftUI's `searchable`, as macOS 14 can't focus a searchable field nor take ↓ and Esc from it. The search lives with the window and is never stored. Every word must match, in any order, ignoring case and accents, among what a row shows. The model holds the search, so both modes and the tests narrow the same way. Searching includes what the lists hide, and in TODO mode opens every fold and stack, though stale requests stay out of Review.

### UI checks are scripts driving the real app in-process, invisibly, and snapshot runs only read

`Scripts/snapshot.sh` launches the app invisibly with windows off every screen and writes PNGs: agents can't launch a GUI from the sandbox, and any other launch opens real windows on the user's screens. Rather than a new `LOUPE_SNAPSHOT_*` hook per check, a run can take a script (`LOUPE_SNAPSHOT_SCRIPT`) of Playwright-like steps that act, assert and write PNGs, failing via exit status. Elements are found in the app's accessibility tree, so handles are `accessibilityIdentifier`s that also serve assistive apps.

It runs in-process rather than as XCUITest, which takes the real screen, mouse and keyboard from the user and would need a VM to hide. Input is synthesised `NSEvent`s on the app's own queue, never through the window server, so the user carries on meanwhile. The cost is doing some of the window server's work by hand: activating the app would steal the keyboard, so the window reports itself key; an off-screen window gets no mouse positions, so the script drives hover tracking itself; SwiftUI builds its accessibility tree only when asked, so the run asks at launch; context menus aren't shown, as they'd track the real mouse.

A script can click Merge or Submit, so every snapshot run sends GitHub only reads (and `POST /markdown`), refusing writes before they leave the process; git only reads, fetches into `refs/loupe/` and writes Loupe's own objects; opening the browser or an editor is refused too. Refusals are recorded so a script can assert a click tried the right write. Popovers, which AppKit moves onto a real screen, are made transparent.

### The UI scripts are a suite of their own, against the tests' fake GitHub

Against live GitHub and Glen's data, scripts changed as his PRs did, and nothing ran them. They're now a suite in `Scripts/ui-tests/`, run by `Scripts/ui-tests.sh` beside `swift test` rather than inside it: each launches the real app, needs the window server and runs unsandboxed, and a script failure should name the broken UI behaviour without hiding a model test's. A suite run is hermetic (`LOUPE_FIXTURES`): GitHub is the tests' own fake serving the captures under `probe/`, moved into a library the app links but uses only under that switch, since a separate copy would drift. The app can't link Testing, so the fakes throw on mismatches, and a request no fake answers fails the script rather than falling back to the network. Checkouts come from `FakeRepository` with fixed dates so oids repeat; each script gets its own database, checkouts and bundle id, so nothing leaks and scripts run in parallel; ages are judged by a fixed time so quiet and stale PRs stay put. Live runs remain for ad hoc checks against real data.

The suite is kept quick enough to run after every UI change: scripts wait for the main thread to go idle rather than a fixed delay, and bundle copies are kept between runs, as macOS checks every new executable on first launch. Each script still launches the app afresh, as sharing a launch would make results depend on earlier scripts.

### A conflicting PR's files are found by merging locally into the base branch's fetched tip, and marked as it opens

Glen asked which files a PR conflicts in. GitHub doesn't say (GraphQL and REST give only `mergeable` and `mergeStateStatus`), so they're found locally with `git merge-tree --write-tree --name-only`, the rebase replay's machinery, writing nothing into the checkout. The base is the base branch's current tip, fetched into `refs/loupe/pull/<number>/base`, because GitHub judges `mergeable` against that tip but moves `baseRefOid` only on a push, so merging into `baseRefOid` said "no conflicts" for good once the base moved on. The diff itself still runs from `baseRefOid`, matching GitHub's files changed. Offline, it says the fetch failed rather than answering for an old base.

Only PRs GitHub flags are checked, as the tab loads and again when the stored PR turns conflicting, since GitHub works `mergeable` out lazily; so most tabs do no extra work. Conflicting files are marked in the file list, and the header's Conflicts badge opens a popover listing them, clickable where the PR changes them. Only paths are shown; `merge-tree`'s messages could give the kind of conflict. For a script's `hover` to open such a popover, a scripted window reports the script's pointer as the mouse location.

### The diff's code is the system monospaced font at 13pt, and its threads' text scales with it

At Glen's request the code is a size up from 12pt, rows still five thirds the font size, as GitHub's are; Monaco and other editors' row heights were tried side by side and dropped. Threads and comment boxes over the diff scale their text with the code, so comments stay as large as it; over the conversation they stay at system sizes. The diff's layout ignores font leading, so each row is exactly as tall as its paragraph style says whatever the font.

### Each commit in the conversation's timeline shows when it was made

Each commit row shows its relative time, so a push can be placed among the comments. It's `committedDate`, as GraphQL doesn't say when a commit was pushed, and a rebase can leave it earlier than the push.

### Every action has a shortcut, and `?` lists them all

Glen asked for a key for every action and a list on `?`. Each shortcut is defined once, in `Shortcut`, from which the menus, the review keys' monitor and the `?` sheet all read, so none can be left out of the list. Plain keys, taken only while no text can be typed, move through the review as on github.com and in mail clients; everything else is a ⌘ menu shortcut so it works from a comment box. ⌃⌘ combinations are safe there, as text takes ⌃-letter only without ⌘. The verdict shortcuts ask first, though their buttons don't: a key is easier to hit by mistake and a verdict can't be taken back. The alert is AppKit's, shown from the menu action, so no model flag can be left set if it fails to show.

### Failed CircleCI jobs are read from the API the `circleci` CLI uses, shown natively

A PR with failed CircleCI checks gets a "CircleCI" row showing each failed job's step output, tests and artifacts. They're read from the v3 API the `circleci` CLI uses, with its signed-in token, rather than by running the CLI: a request is quicker than a process, and a fake CircleCI can serve the tests. v3 knows jobs only by id, so an older project's numbered job link goes once through v2. Step output is the full output, as CircleCI's condensed form cuts the context around the error. Ended jobs are kept in memory, as they never change, but not stored, as rereading is quick. Artifacts open in the browser, which CircleCI's web sign-in serves.

### To review is sectioned into To review, Reviewing and Approved, beside Mine in a resizable split

The PRs asked of the viewer are split by how far they've got, so what waits on them stands apart from what waits on the author. An approved PR's later commits show as a badge rather than moving it, as new commits alone ask nothing of the viewer. It's one GitHub list split in the model, so a review moves a PR without a refresh. Three columns beside Mine gave three quarters of the window to reviews though most time goes on Mine, so it's one list with a heading per stage, beside Mine with a draggable divider. SwiftUI's `HSplitView` can't save its divider, so the split is Loupe's own. Headings are plain rows, as section headers stay pinned and let rows show through.

### A merged PR shows its merge commit's checks, and a tab follows running checks every 15 seconds

Once merged, what matters is whether the base branch's CI passed on the merge commit, so the header shows its checks too, while the head's stay as they describe what was reviewed. A check finishing brings no notification and the lists' refresh is too slow to watch, so an open tab polls checks while `PENDING`, and a merge commit's while merged in the last day, a day being ample for CI while stopping a merge commit without checks being asked about for ever. `EXPECTED` isn't followed, as a required check that never reports leaves it so for ever.

### A rendered file's frontmatter shows as YAML code

`POST /markdown` doesn't know YAML frontmatter, so it rendered as a rule and a run-together heading. A rendered file's leading `---` block is now sent as a fenced `yaml` code block; drafts are left alone, as comments have no frontmatter. github.com's table view was passed over, as it needs a YAML parser and renderer of our own; the code block shows exactly what was written.

### A conversation thread shows the lines it's on, numbered and highlighted

As on github.com, a thread's snippet ends on the commented line and, for a multi-line comment, starts at its original start line, numbered from the thread's own commit. It's a table rather than spans in a `<pre>`, where each newline between them drew as a blank line, highlighted by the diff's tree-sitter highlighter with the whole hunk parsed for context. A long range shows only its last few lines under a strip revealing the rest; the page runs no script, so the strip is a hidden checkbox's label that the stylesheet reads.

### Nothing is fetched while the screens sleep or are locked

Loupe crashed with the screen locked when a refresh finished or failed in sleep: AppKit's layout looped, SwiftUI's hosting view asking for constraints each pass, until AppKit stopped the app. Which view keeps asking isn't known, but nobody sees the window then and the network comes and goes, so rather than chase it, refreshes and watches stop while the screens sleep or are locked and resume at once when awake and unlocked. A refresh stopped part way isn't reported as a failure, as it says nothing about GitHub.

### To review's rows each have an id of their own

Built as a `ForEach` of stages with conditional rows, only To review's PRs had ids, and a refresh moving rows between stages crashed AppKit's table as it measured a row's height. It's now one flat run of rows, each with its own id, so the table is told plainly which row went where.

### Someone else's PR the viewer approved can be merged from under the approval

GitHub lets a reviewer with write access merge, and once the viewer has approved, merging is often what's left, so under "You approved" is a small Merge link, sized so the approval stays the point. It merges as the merge box does, with the same readiness and confirmation. While GitHub won't merge, it's greyed with the reason on hover rather than in red, which would outshout the approval. A draft offers none, as leaving draft is the author's call. Write access isn't looked up: GitHub's refusal says so.

### A suffix Linguist doesn't know is passed over for colouring

Files such as `database.yml.ci` were plain, as Linguist goes by the last extension, so when Linguist finds no language the highlighter tries again without it. A suffix Linguist knows always wins, even without a grammar. Only the highlighter does this: whether a file renders as Markdown goes by Linguist alone, as GitHub wouldn't render `README.md.example`.

### A thread GitHub calls outdated but made on the head stays on its lines, with its code built by Loupe

GitHub's REST endpoint accepts a comment's `line` outside the hunks but can't place it: it gets an empty diff hunk, and the thread is `isOutdated` from the start. This settles the question "New comments start from a "+" in the gutter, on a line or a selected range, wherever GitHub can place the lines" left open. A thread GitHub calls outdated whose original commit is the head is taken as current, as nothing has moved its lines; once the head moves GitHub's word stands, as Loupe can't tell without diffing. An empty hunk is rebuilt from the checkout at each fetch; there's no network fallback, as revealed lines have none.

### A line with no newline after it ends in a ⊖, as on GitHub

git's `\ No newline at end of file` was never shown, so a change only to a final newline looked like a line replaced by itself. Such a line now ends in a muted ⊖, gutter-tagged so copies leave it out. A row of its own, as `git diff` prints, would read most plainly but would be a row with no line to anchor or comment on.

### Emoji in comments: GitHub's own by name, and `:name:` completion

GitHub's own emoji (`:shipit:` and the like) come as an `<img>` and showed as nothing; they now show as their `:name:` rather than fetching an image. Typing `:` and a few letters offers matching emoji through `NSTextView`'s own completion (`complete(_:)`) rather than a popover of ours, which gives the keys and placement for free. Names come from `GET /emojis`, kept in memory only, as a launch that can't fetch them just offers nothing. Offering the list late, when names arrive mid-word, was tried: `complete(_:)` outside a key press runs AppKit's own event loop, which hung the UI scripts.

### Mermaid diagrams are drawn by a vendored Mermaid, in the app's own script world

GitHub leaves mermaid blocks for github.com's script to draw in a frame from another host, which would need a page script, a policy letting the frame in and the network; instead Mermaid is vendored, pinned and refreshed by `Scripts/update-mermaid.sh`, and draws offline. It runs in a content world of the app's own, so the pages still run no script of their own and GitHub's HTML can't reach it, and only on pages with a diagram. A page counts as loaded only once its diagrams are drawn, so none shows first as code. Mermaid's `strict` security level disables click handlers and sanitises labels. 11.x was chosen over 12.x, whose build is much larger for the ELK layout and a few new diagram types.

### Terraform Cloud's plans show in the PR, as Terraform prints them

A PR Terraform Cloud planned gets a "Terraform" row summing resource changes across workspaces, from the commit statuses' descriptions, so it needs no token or request beyond GitHub's. Only the head's runs are shown, as a merged PR's applies aren't plans to review.

Every workspace's plan is read from Terraform Cloud's API, GETs only, as the PR is shown and when its checks change, so a click usually finds it ready. Finished plans never change, so they're kept in memory. A pending plan says whether its run is still queued, as runs often queue for minutes and the check alone doesn't say whether it's stuck. A plan is written as `terraform plan` prints it, which reviewers already know. It's built from the JSON plan, as a structured log lacks the attributes; the JSON carries no provider schemas, so a nested block reads as an attribute holding an object. Drift isn't shown.

The token is the one `terraform login` stores, or `TF_TOKEN_<host>`, read afresh for each plan and kept nowhere. It goes only to the run's host's API: the JSON plan and log come from signed links on another host, followed without it. HCL credentials blocks and credentials helpers aren't read, as they'd need an HCL parser or running helpers for a case Glen doesn't have.

### A UI script hands out its own events, focuses opened popovers and ignores the hidden cursor

After macOS 27.2 the UI suite failed random scripts, from things true of a never-activated app. Events the app posts sit queued until the window server next sends something, so the run hands them out itself, from a run loop source rather than a main queue job, as the completion list runs its own event loop and the script must keep running within it. Its windows never become key, so the run focuses opened popovers itself. SwiftUI drops hover while the cursor is hidden, which typing anywhere causes, so script runs override AppKit's private `+[NSCursor _isHidden]`. With every display asleep a window's fade never finishes, so snapshot runs' hover popovers don't fade.

### Web views follow the system appearance, in GitHub's dark theme when dark

The web views follow the system appearance, as the native diff does; they were once pinned to light at the user's preference then. The stylesheet adds Primer's dark values behind `prefers-color-scheme`, every colour a palette variable so nothing is left light on dark. Switching restyles open pages without a reload, redrawing Mermaid diagrams, which are coloured as they're drawn. WebKit draws pages in its own process, so their content isn't in the accessibility tree; UI scripts find web views by the `github-page` identifier.

### A Terraform plan is a row per resource, collapsed, coloured by kind

Printed whole, a real plan runs to hundreds of lines per resource, so what's changing couldn't be seen at a glance. The pane now lists a collapsed row per resource change, as Terraform Cloud and GitHub's files do. A replacement names what forces it on its row, as that's what a reviewer most needs to catch, and destroys and replacements are tinted red so a scan shows the danger. Expanding a row shows its block as `terraform show` writes it, so it stays familiar. Keywords take purple rather than the palette's keyword red, as red here means destroying.

It's still one read-only text view, not a list of views, so text selects across rows and long plans scroll fast. ⌘F searches the fully expanded text and expands a match's row, so no match is silently missed. A snapshot run doesn't dim for find, as its off-screen window draws a dimmed text view blank.

### A link in GitHub's HTML shows where it goes as its tooltip

GitHub leaves references like `#123` to github.com's hovercards, which a page with no script or session can't show. So each link to a PR gets a native tooltip of its title, led by "[merged]" once merged, as a reference to finished work reads differently; unstored PRs are looked up in one GraphQL request of aliased `resource(url:)` lookups. Other links show their URL, as link text often hides where it goes and the pages have no status bar.

### An approved PR with nothing pushed since opens at the end of its conversation

An open, approved PR with nothing pushed after its latest approval opens its conversation at the end, as what's left to read is how it was approved, the checks and the comment box. "Since" is read off the timeline's order, so nothing more is stored. It applies only as a tab first shows the conversation, so a background reload keeps the reader's place.

### A comment-only review keeps a requested PR in To review

To review dropped a PR the viewer had only commented on, believing GitHub keeps the request pending; it doesn't, so the PR vanished. It's now kept under Reviewing while open if the viewer's latest review is a comment and they were asked at some point, a team's request included. Drive-by comments on PRs nobody asked them about still don't list it. Once commented on it goes stale by last activity rather than the request's age, as it now waits on the author.

### The app's key monitors are asked in a set order

AppKit asks local key monitors in no promised order, and it varied between runs, so a snapshot run's key delivery sometimes took `?` from the review keys and failed UI scripts. All the app's key handling now goes through one monitor, `KeyMonitors`, in a set order: text editing first, the app's own after, the snapshot run's last.

### A PR GitHub made no ref for is fetched by its head

GitHub occasionally never makes a PR's `refs/pull/<N>/head`, leaving its diff unfetchable. When that fetch fails, the head commit is fetched by oid, which GitHub serves; the branch isn't used, as a fork's lives in another repo. If both fail, the PR ref's error is shown, as that's what's wrong. "Open in" still needs the ref, to tell a fork from the repo's own branch.

### A PR's deployments open from its header

A PR whose commits are deployed gets a header button opening the deployment, from the timeline's deployed events. Each environment's latest successful one with a URL is kept, so a failed or running deploy leaves the one before standing; one of an older commit is marked, as it isn't what's being reviewed.

### A hunk is parsed with its brackets balanced

A hunk's unmatched brackets, closing blocks opened above or opening ones closed below, threw the code around them into the parser's error recovery, losing its colours. Each side is now parsed with leading closers blanked to equal-length spaces and hidden closers appended. Brackets are matched outside strings but not comments, so a stray one in a comment can add a closer, which costs little.

### Files can be listed in dependency order, top down or bottom up

A change through several layers reads best in dependency order: top down, from the code using the rest, or bottom up. Each tab can list files by folder, top down or bottom up. In dependency order files are flat rows, as a tree can't hold an order, grouped by use, with unlinked files last; ties go as the tree lists them, so bottom up isn't top down reversed. A file's declarations, stories and tests follow it either way up, so each is read with what it's for.

Dependencies come from the changed files' imports, read at the head and resolved only to other changed files. A language server would resolve names exactly but needs the head checked out with dependencies installed and seconds to index; matching declared names against words in other files joined nearly every pair, so imports are the backbone. A deleted file's edges are taken from the base, so a removed package groups with its former importers.

Tabs open top down, as ordering is quick enough to wait for, the list held until it arrives rather than reordered under the reviewer. Where no shown files link, the folder tree shows them better, so such changes open by folder. If dependencies can't be found, the list silently falls back to folders.

### How each language links files

- Go: an import resolves to a package directory's changed files under the nearest `go.mod`. Within a package, which has no imports between its files, a file uses those defining the top-level names it uses; methods and fields aren't counted, their names being too common.
- Scripts: imports and `require` resolve as bundlers and TypeScript do, bare specifiers through the nearest tsconfig's `paths`; unmapped ones are npm packages. tsconfig `extends` and monorepo package names aren't followed yet.
- Terraform: a directory's `.tf` files share one scope, so a file uses the one defining what it refers to, and a local `module` source uses that directory's files. A small module's files are also linked as one, as it reads as one change, but a larger directory such as a root configuration holds unrelated changes.
- Swift: `Sources/X` and `Tests/X` are target X by path; within a target a file uses those defining the top-level types it names, as matching every declared name joined nearly every pair. `Package.swift` isn't read, so `path:` targets aren't known.
- Stylesheets: `@use`, `@forward` and `@import` resolve as Sass does.
- Ruby and Rails: Rails loads each constant from the file its name gives, so a constant uses the changed files matching it; by convention only, so an unrelated namesake can join, which is rare in a PR's few files. ERB is parsed, so views use helpers and partials, controllers their views, and routes their controllers.
- Protos and GraphQL: a proto uses the protos it imports, and code uses a proto or schema through generated names; each is an interface link, as "Interfaces lead their group either way up" describes.
- Paths: a string naming a changed file uses it, so a test joins the fixture it loads.

### Git's exit is waited for by its termination handler

`Process.waitUntilExit()` waits by spinning the current thread's run loop in slices, and on git's threads, which have none, it returned long after git exited, most of a quick call's time. Each run now waits on a semaphore its termination handler signals.

### The dependency pass parses files in parallel, each once

Each file is parsed once, by one query per language, across all cores, which made parsing several times faster; grouping is cheap since test matching stopped comparing every pair of files. Even the largest real PRs tried, one reading both sides of hundreds of deletions, take a few hundred milliseconds at most.

### Companions are ordered with their subject, and fixtures and READMEs join what they're for

A file and its companions are ordered as one, rather than ordered apart and moved: moving a test after its subject left fixtures only it used ahead of the subject, and a story's extra dependencies split it from its tests. A README joins and follows the changed files beside it. A test named for no changed file is taken as the test of the file its code uses most, so it doesn't come before what it tests; ties go to a tied file using the others, as the test reaches them through it, since going by path alone could put a used file first top down.

### Dependency rules return typed links, and the graph knows no languages

Each way files link is a rule returning links that each say why, and the graph orders by the link's kind rather than file names. So a new language adds links without touching ordering, and `Loupe --dependencies` prints a PR's groups and links for checking a reported ordering.

### Typing @ in a comment box offers who to mention

As on github.com, `@` at a word's start offers who to mention, the PR's participants first, then the reviewer picker's candidates, fetched once a run per repo, so nothing is asked of GitHub per keystroke.

### Interfaces lead their group either way up

Protos and GraphQL schemas lead their group in both orders, as the public interface is where to start reading; making a proto "use" its code would have put it first top down but last bottom up. Code meets a schema only through hidden generated files, so without these links a field added across them listed as unrelated groups. Linking every resolver importing the one generated GraphQL module to every changed schema was passed over, as it would join unrelated resolvers.

### Videos uploaded to GitHub play from addresses signed for the viewer

A video uploaded to a PR comes as a `user-attachments` address that answers only a signed-in browser, and the app's pages share no cookies, so it never played. Now a page asks the app, which sends a `HEAD` with the viewer's token to that address, and no other host or path, handing back the signed S3 address it redirects to. That expires within minutes, so a failing video is re-signed, but not one failing soon after signing, so a video GitHub won't sign doesn't ask for ever. Proxying through a URL scheme handler would avoid the expiry but would have to serve the byte ranges WebKit's player asks for.

### Each markdown box keeps its own undo

The markdown boxes used whichever undo manager their place in the window led to: a popover's box used the main window's, so ⌘Z after it closed undid into a freed box and crashed, and a box in the diff's text view got no undo. Each box now has its own undo manager while focused, so typing is undone only in its box.

### The lists' badges take the tabs' colours, all on the repo line

Glen asked for the lists to match the tabs. The badges take the tabs' status colours from one `PullRequestStatus`, so a word reads the same wherever it shows, and all sit on the row's repo line, cut first in a narrow column.

### List rows are two lines, and stacks fold in the lists too

Glen asked for rows to fit on two lines, so the author, checks and times line is gone, its contents moved onto the repo and title lines. Glen also wanted stacks foldable in Mine and To review, as in TODO mode; there they start shown, as the lists always showed them. The fold control is inside the row's button, which VoiceOver sees as one element, so the row also offers an accessibility action. Fold state is kept in user defaults so a folded stack stays out of the way after a restart.

### Code embedded in strings is coloured as its own language

Glen wanted SQL in strings highlighted, which is mostly how Go and Ruby hold queries. Editors' injection queries were passed over, as CodeEditLanguages doesn't ship them for most grammars; instead a heredoc whose tag names a language (`<<~SQL`) takes it, and a string opening with a SQL statement takes SQL's grammar. Only capitalised statements with enough of their shape count, so an HTTP method or Go's lower-case errors stay strings.

### ⌘K searches the lists from any tab

In a PR's tab ⌘F finds in the diff or comment, so finding another PR took two steps. ⌘K, the usual key for jumping to something by name, shows the lists with their search focused from anywhere, keeping and selecting what was typed. ⌘F is unchanged.

### A search also finds what the viewer merged or closed this month

Glen wanted to find semi-recently merged PRs without them being in the way, and "Show closed and merged" mixes every stored one in with the open ones. A search now also lists the viewer's PRs merged or closed this month in a section after the open matches. A folded "Recently merged" section in Mine was passed over for now. The UI suite can't show it, as fixtures hold no merged PRs, so the model's test covers it.

### The Conversation row counts what others have said since it was last read

An approval with comments was easy to miss from the diff, as the header's tick looks the same either way. So the Conversation row counts comments by others since the viewer last had it in front; bare approvals and change requests aren't counted, as the header shows them. Glen chose this over marking the reviewer in the header, changing TODO's reason or a note by Merge. What's read is stored per PR as GitHub's time of the newest thing shown, not the local clock, so a fetch landing later doesn't mark unseen comments read.

### A search keeps PRs just merged in their place

Glen wanted a PR merged in the last couple of days to stay in date order among a search's matches, dimmed, rather than drop to "Merged and closed this month", as what was just merged is usually what's sought. In TODO mode, which orders by how near done, it leads its section; Glen chose this over leaving it in the merged section.

### Moved and renamed functions are noted at both ends, and the lines that only moved are muted

A refactor that moves code reads as red and green blocks to compare by eye. Loupe finds functions, methods and types removed in one place and added in another, across files too, or renamed, and notes it at both ends; the idea and its thresholds came from gnosis (MIT). Detection (`MovedSymbols`) reuses the highlighter's hunk parsing, so it needs only the diff, no checkout. Definitions are fingerprinted by their tokens with their own name masked, so a rename keeps it, and pair only when clearly beating every rival, as a wrong "moved from" is worse than none. Removed and added in place under one name is an edit, not a move.

Lines the other end also has are tinted a muted version, so a one-line edit in a moved function stands out, while still plainly part of the diff. The note is gutter-tagged text at the row's end, costing no height and left out of copies, rather than a block between rows.

### A hunk's header names the definitions it's in, and offers to show the whole function

Git fills a hunk header with the nearest declaration-looking line above, often a function that closed before the hunk. Once the head's file is read from the checkout, it's parsed whole and each header names the definitions around the hunk's changes, found by node type so every grammar gets them without a per-language query. A hunk that only removes lines is placed by the base's definitions, as the new file may have nothing left there; without a checkout, git's text stays. A "Show whole function" button reveals the innermost definition. The idea came from gnosis (MIT), which reveals short enclosing definitions automatically; Glen chose a button, so nothing is revealed until clicked.

### Hiding whitespace hides changes that only reformat code too

gofmt, prettier and rubocop leave churn that hiding whitespace doesn't: trailing commas, quote style, semicolons, redundant parentheses, rewrapped lines. Glen chose to fold hiding it into the whitespace toggle rather than add a control. The idea and its safeguards came from gnosis (MIT).

A change block is undone in the head's file and both texts parsed whole; if the trees' shapes and tokens, less what formatters add or drop, match, it only reformats. Comparing the shape keeps it safe: a line break or `;` changing statements, parentheses changing precedence, or Python's indentation all change the tree. Whole files are parsed, unlike `MovedSymbols`'s hunk sides, as a hunk side seldom parses cleanly and a parse error must leave a block alone. A block stays when a string's contents or an import change. Unlike gnosis, comments count as code, as Glen wants to see comment changes. A thread on a rewrapped line sits under the row it became, a new comment posting the head's line.

### A Terraform plan says what a `removed` block leaves alone

A `removed` block with `destroy = false` gives a `forget` action, which the pane called an import. It now reads as the CLI writes it, but grey rather than the CLI's red, as red in the pane means destroying and nothing is, and uncounted, as the "Plan:" line doesn't count it. An unknown action says so rather than claiming an import. `Loupe --terraform-plan <plan.json | run URL>` prints a plan as the pane reads it (GETs only), so the reader can be tried on a real plan without the app.

### Moved code includes functions written inline and pulled out into a named one

A common refactor pulls an inline handler out into a named `const`, often re-wrapped and lightly changed, and wasn't noted, as only named definitions were candidates. Unnamed function expressions are now candidates, and a named one is fingerprinted by the function alone, so the two match; with no name changed they need a same-name match's similarity rather than a rename's. A JSX hunk of attributes is parsed inside a stand-in element, as alone `onSubmit={async …` read as a method named `async`, and a definition parsed with errors is no longer a candidate, so a fragment misread as something else can't match.

### Inside a moved function, re-wrapped lines read as moved too

A moved body's lines are matched one for one, so a call wrapped differently at each end read as edited. Runs of unmatched lines now count as moved when swapping them back passes the formatting check, so only real edits stay coloured. A body that doesn't parse alone, such as a class method, gets no such help.

### A PR based on a branch since merged can't be merged until it's retargeted

GitHub moves a PR off its base only when that branch is deleted after its own PR merges; until then, or with auto-delete off, merging it merges into the merged branch, and Loupe's "Merge #N first" block lifted at once. Now while a PR's base is the head of a PR known to have merged, the merge is blocked and the box offers to retarget onto where that PR merged, staying blocked until GitHub has worked out whether it merges there, so checks run against the new base first; retargeting and merging in one click was turned down as it would merge before those checks. Only merged PRs Loupe has stored count.

### A reply while a review is pending joins the review

While the viewer has a review pending, a reply goes into it through GraphQL's `addPullRequestReviewThreadReply`, as on github.com, and is submitted with the review; otherwise it still posts at once through REST. GitHub refuses a comment posted at once while a review is pending, and holding a reply back from a review the viewer is in the middle of would surprise them. The composer's button becomes "Add review comment" to say so. Replies to the viewer's own pending comments still aren't offered.

### The commit picker also offers what's changed since each other reviewer's latest review

Seeing what a colleague reviewed, and what came after, is as useful as seeing what's new since your own review. So the picker offers "Since alice's review" for each reviewer's latest submitted review but the viewer's and the author's, newest first, with reviews made against the same head in one row ("Since alice's and bob's reviews"), and none for a review made against the current head. The head comes from each review's `commit` in the timeline, not `latestReviews`: that one drops a reviewer once they're asked to review again, and it counts a bare reply in a thread as a review, whose `commit` can be an older head the thread was on. The timeline leaves bare replies out, and it's in order, which breaks ties in GitHub's whole-second times.

### Any commit the conversation names offers the changes since it, from a ⋯ menu

A reviewer often wants what's changed since a point they pick: a commit they last looked at, an end of a force-push, the head someone reviewed. So each commit row, force-push and submitted review in the conversation has a ⋯ whose native menu offers "Show Changes Since <oid>" for its commit, both ends of a push, or the commit the review was made on, which the review's header now names. Choosing one shows the files with it picked in the commit picker, where it stays a choice while the tab is open, reusing a choice the picker already has for that commit. The head offers nothing, as nothing is since it, so a row whose only commit is the head has no ⋯. Making the oids themselves links was tried first, but they read as plain text until hovered, so nobody would find them; the ⋯ is where a Mac user looks for more. The page runs no script, so the ⋯ is a link the app catches, and it pops the menu under the ⋯ natively. A merge's commit offers nothing, as the head is behind it.

## Not yet decided

Nothing is pending.

### Code pulled out of a function into a new helper is noted as extracted

A refactor that moves a function's body into new helpers, often split and with its variables renamed, wasn't noted, as only whole definitions removed and added were paired. Now a new named function left unmatched is compared with the code each hunk removed outside any candidate, by 4-grams with plain lower-case names masked so renames don't hide it; when enough of it comes from one place, clearly more than from any other, both ends say "Extracted from" and "Extracted into", and lines carried over unchanged are muted. Glen chose catching renamed and split extractions over only near-verbatim ones. Tried on 119 recent PRs, two kinds of wrong note were found and ruled out: unnamed functions, such as tests' callbacks, look alike once masked, so only named ones count; and masking member names too made any `this.x()`-heavy code match. A new function named like one the removed code defined was moved or rewritten, not extracted.

### A stack that forks shows every branch in the header

Branches stacked on the same PR (possible only through branch chains, as GitHub's own stacks are one line) were side by side in the header's stack line, which ended there, and from a PR on one branch the others didn't show at all. The header now shows the whole stack from any of its PRs: a row per path from the bottom to a top, each after the first starting with `↳` under the PR it forks from, the shared start left as space, as a git graph reads. Glen chose the whole tree in the header, at the cost of a row per extra branch, over keeping one row with the rest in a popover or behind fork badges. The lists already showed a fork as a tree.

### "Open in" asks first when another worktree has the PR's branch

git won't check a branch out in two worktrees, so "Open in" would fail with git's error when the PR's branch (its own name or `pr-<N>`) was in another worktree. It now asks in a sheet showing each one's folder, branch and state: open that worktree in the editor, or remove it and check the branch out in the checkout as usual. Moving is offered only when both are clean (no uncommitted changes, untracked files or operation under way), as git removes only a clean worktree and Loupe switches only a clean checkout; nothing is forced. The sheet says removing deletes the folder, ignored files included, since `git worktree remove` does so silently; the branch and its commits are kept. Opening a clean worktree first brings its branch up to the PR's head as the checkout's would be; one with changes is opened as it is, and the alert says so.

### A diff that couldn't be produced says so in the sidebar too

A PR opens on its conversation, which covers the pane where a failed diff says why and offers Try Again. With no files in the sidebar either, the failure was invisible and the reader couldn't reach Try Again. So the sidebar shows the error and Try Again where the commit picker and files would be, and the failure is logged.

### A PR whose base moved reloads on coming back to it

When the branch a PR is stacked on is rebased, or the PR is retargeted, its changes change with no commit of its own, so the new-commits check didn't see it and the diff stayed as it was. A moved `baseRefOid` or `baseRefName` now reloads the diff when the viewer comes back to the tab, as new commits do, chosen by Glen over a banner. While the tab is being read it isn't offered, since the reader's own commits haven't changed. `baseRefOid` stays where the base was when the head was last pushed, rather than following the base branch, so a busy base like master doesn't cause reloads.

### Terraform plans are read from CircleCI's plan jobs' logs, not Terraform Cloud

Terraform Cloud is no longer used: CI plans each root module ("env") as a CircleCI job, and posts a `terraform/<env>` commit status in Terraform Cloud's words linking the job. The pane now lists those statuses and reads each plan from its job's log, through the same client and `circleci` CLI token as the CircleCI pane, so there's no new sign-in. The jobs keep only a binary plan, and a JSON plan kept as an artifact would hold sensitive values unredacted, so the plan is read as `terraform plan` printed it, from the last "Terraform will perform the following actions:" to the "Plan:" line and outputs. Each row and block is the CLI's own text, coloured by kind as before; the JSON renderer, Terraform Cloud's client and the `terraform login` sign-in banner are gone. As CI plans every env on every PR, an env whose status says it has no changes is read only once chosen. Statuses not in this shape, such as CircleCI's own `ci/circleci: plan-<env>`, aren't recognised, as they carry no counts.

### CircleCI's own `ci/circleci: plan-<env>` statuses count as plans too

Until CI posts the `terraform/<env>` statuses everywhere, the plan jobs' own CircleCI statuses list their envs too, for any env without a `terraform/` status, so the pane works on today's PRs and the fallback can be dropped later without touching the rest. Their words are CircleCI's ("Your tests passed on CircleCI!") and say nothing of the plan, so every planned env's plan is read when the PR is shown rather than only those with changes, and the env list and sidebar take their counts from the plans as they arrive.

### CircleCI's plan jobs are recognised as `<env>-plan` and `plan-<env>`

CI renamed its plan jobs to put the env first. Both names are read, since a PR whose CI hasn't run since keeps the old one.

### After a push, the earlier commit's Terraform plans stay, marked, until the new ones start

CI only creates the plan jobs once earlier jobs pass, so for a while after each push the head commit reports no plans and the Terraform section vanished. The tab now keeps the last head's plans while the new head's checks are still running without any, marked "earlier commit" in the sidebar row and the pane's bar; once the new head's plan jobs report they replace them, and if its CI finishes without planning there are none. Only what the open tab has seen is kept, so a PR opened mid-push has nothing earlier to show.

### The Reviewers picker sends its ticks once it closes

Ticking or unticking someone in the picker used to ask or withdraw them at once, so a slip, or ticking someone on the way to someone else, notified them. Now choosing someone only ticks or unticks them in the picker, and choosing them again takes it back; what changed is sent as the picker closes, however it closes. A refusal then shows as the warning beside the Reviewers button, as the picker is gone. The re-request button on a reviewer in the header still asks at once, as it is a single deliberate click.

### The PR view takes in new activity all at once

The header and merge box read the PR as the lists store it, which arrives a few seconds before the conversation the tab fetches for its activity. So Merge could turn green, or Approved show, before the comments that came with the approval, and the viewer might merge without reading them. The tab now shows the PR as it was when its conversation last caught up, until the conversation of any newer activity (a new update time, state, review decision, or count of commits, comments or threads) has landed, then both change together. Checks and merge state alone bring no activity, so they still show at once. The diff's own logic, such as offering new commits, still follows the stored PR. Merge sends the head it shows, so GitHub refuses a head pushed since rather than merging commits nobody has seen. After the viewer's own merge, retarget or "Ready for review", the conversation is fetched at once rather than after the usual settling delay, so the view isn't held.

### Cycles are read from where code enters them, and tests don't make them

In one Go package, files often use each other both ways, and a same-package test reaches whatever it needs. As a test is ordered along with the file it tests, its uses joined that file into cycles with files that use it, and a cycle kept the folder's order, so a helper could lead top down ahead of the file that used it. Now a companion's uses count only where they make no cycle, giving way to its subject's own. A cycle that remains starts top down from the files that code outside it uses, by the files themselves rather than their tests, and ends there bottom up; with no such way in, or every member one, it keeps the folder's order.
