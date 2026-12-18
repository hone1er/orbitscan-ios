// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Shows one sheet after another. iOS drops a sheet that is asked for while the one before is still sliding away,
/// which takes about a third of a second; Studio often answers faster than that. So the next sheet waits here.
///
/// `isDismissing` becomes true only when `presented` goes from a sheet to nil. SwiftUI answers each of those with
/// one `onDismiss`, which must call `didDismiss()`.
struct SheetQueue<Item: Equatable> {
    private(set) var presented: Item?
    private(set) var queued: Item?
    private(set) var isDismissing = false

    /// Show a sheet, now or as soon as the one before is gone. The newest request wins.
    mutating func present(_ item: Item) {
        if presented == item { return }
        if presented == nil && !isDismissing {
            presented = item
            return
        }
        queued = item
        close()
    }

    /// The app closes the sheet. Nothing follows it.
    mutating func dismiss() {
        queued = nil
        close()
    }

    /// Close or forget the matching sheets. Others stay.
    mutating func dismissIf(_ predicate: (Item) -> Bool) {
        if let queued, predicate(queued) { self.queued = nil }
        if let presented, predicate(presented) { close() }
    }

    /// The user closed the sheet. Returns which one, or nil when the app had closed it already.
    @discardableResult
    mutating func userDismissed() -> Item? {
        let previous = presented
        close()
        return previous
    }

    /// The sheet is gone from the screen. Shows the next one.
    mutating func didDismiss() {
        isDismissing = false
        guard let next = queued else { return }
        queued = nil
        presented = next
    }

    /// A matching sheet is on screen or comes next.
    func isActive(_ predicate: (Item) -> Bool) -> Bool {
        presented.map(predicate) == true || queued.map(predicate) == true
    }

    private mutating func close() {
        guard presented != nil else { return }
        isDismissing = true
        presented = nil
    }
}
