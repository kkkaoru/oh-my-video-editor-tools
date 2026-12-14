import Foundation

/// Which takes a comparison opens with: the newest few, the starred one always among them.
///
/// A take comparison listens to a handful side by side, so the list is capped rather than showing
/// every take ever made; the starred take stays in even when it is old, because that is the one
/// being judged against the rest.
public enum TakeCompare {
    public static let limit = 4

    public static func selection(from takes: [Take], limit: Int = limit) -> [Take] {
        guard takes.count > limit else { return takes }
        var chosen = Array(takes.suffix(limit))
        if let starred = takes.first(where: \.starred),
            !chosen.contains(where: { $0.id == starred.id })
        {
            chosen.removeFirst()
            chosen.append(starred)
        }
        return chosen
    }
}
