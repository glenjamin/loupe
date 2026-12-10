import Foundation
import LoupeCore

extension PullRequestTab {
    /// github.com's page for the whole of a file in the shown changes: at their head, or for a
    /// deleted file at their base. Nil until the diff is ready.
    public func fileOnGitHub(_ file: FileDiff) -> URL? {
        guard let range = shownRange else { return nil }
        let oid = file.change == .deleted ? range.base : range.head
        return URL(string: "https://github.com/")!.appending(path: "\(pullRequest.repository)/blob/\(oid)/\(file.path)")
    }
}
