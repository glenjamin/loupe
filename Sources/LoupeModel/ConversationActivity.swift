import Foundation

extension Conversation {
    /// How many comments, reviews with a summary, and thread comments others have made since
    /// `seen`, the newest activity the viewer has had the conversation open for. Never opened, it
    /// counts what came after the viewer's own last word, as that's what they've yet to read.
    public func newActivity(since seen: Date?, viewer: String?) -> Int {
        guard let viewer = viewer?.lowercased() else { return 0 }
        let activity = activity
        let since = seen ?? activity.filter { $0.login == viewer }.map(\.date).max()
        return activity.count { event in
            event.isReadable && event.login != viewer && since.map { event.date > $0 } ?? true
        }
    }

    /// When the newest thing in the conversation happened, anyone's.
    public var latestActivity: Date? {
        activity.map(\.date).max()
    }

    private var activity: [Activity] {
        var activity = [Activity(date: createdAt, login: author?.login.lowercased(), isReadable: false)]
        for item in items {
            let isReadable = switch item.event {
            case let .comment(_, isMinimized): !isMinimized
            case let .review(state, bodyHTML, _): state != .pending && !bodyHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            default: false
            }
            activity.append(Activity(date: item.date, login: item.actor?.login.lowercased(), isReadable: isReadable))
        }
        // A review's inline comments are counted here, once each, along with later replies.
        for comment in threads.flatMap(\.comments) where !comment.isPending {
            activity.append(Activity(date: comment.createdAt, login: comment.author?.login.lowercased(), isReadable: !comment.isMinimized))
        }
        return activity
    }
}

private struct Activity {
    let date: Date
    let login: String?
    let isReadable: Bool
}
