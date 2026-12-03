/// Only text edits start a new delay. Replacing a page task while typing keeps its original deadline.
struct ClipboardSearchDebounce {
    private var query = ""
    private var deadline: ContinuousClock.Instant?

    mutating func deadline(for text: String, now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant? {
        if text != query {
            query = text
            deadline = text.isEmpty ? nil : now.advanced(by: .milliseconds(140))
        }
        guard let deadline, deadline > now else { return nil }
        return deadline
    }
}
