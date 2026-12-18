// SPDX-License-Identifier: MPL-2.0
// Checks the sheet queue order and dismissal guards on macOS, without SwiftUI:
//   swiftc Sources/SheetQueue.swift Tests/SheetQueueCheck/main.swift -o /tmp/sheet-queue-check && /tmp/sheet-queue-check
import Foundation

func check(_ condition: @autoclosure () -> Bool, _ label: String) {
    guard condition() else {
        print("FAILED: \(label)")
        exit(1)
    }
    print("ok: \(label)")
}

enum Sheet: Equatable {
    case connection
    case scanner
    case confirm(Int)
    case trust(Int)
    case signIn(Int)
}

func expect(
    _ queue: SheetQueue<Sheet>,
    presented: Sheet?,
    queued: Sheet?,
    isDismissing: Bool,
    _ label: String
) {
    check(
        queue.presented == presented && queue.queued == queued && queue.isDismissing == isDismissing,
        label
    )
}

func isTrust(_ sheet: Sheet) -> Bool {
    if case .trust = sheet { return true }
    return false
}

// MARK: Empty queue and sequential handoff

var queue = SheetQueue<Sheet>()
expect(queue, presented: nil, queued: nil, isDismissing: false, "a new queue starts empty")

queue.present(.connection)
expect(queue, presented: .connection, queued: nil, isDismissing: false, "first sheet appears at once")

queue.present(.connection)
expect(queue, presented: .connection, queued: nil, isDismissing: false, "asking for the same sheet changes nothing")

queue.present(.scanner)
expect(queue, presented: nil, queued: .scanner, isDismissing: true, "connection closes before scanner waits")

queue.didDismiss()
expect(queue, presented: .scanner, queued: nil, isDismissing: false, "scanner appears once connection is gone")

queue.present(.confirm(1))
expect(queue, presented: nil, queued: .confirm(1), isDismissing: true, "scanner closes before confirm waits")

queue.didDismiss()
expect(queue, presented: .confirm(1), queued: nil, isDismissing: false, "confirm appears once scanner is gone")

// MARK: Dismiss then immediate next sheet

queue.dismiss()
expect(queue, presented: nil, queued: nil, isDismissing: true, "dismiss closes confirm and waits for animation")

queue.present(.trust(1))
expect(queue, presented: nil, queued: .trust(1), isDismissing: true, "trust waits while confirm is closing")

queue.didDismiss()
expect(queue, presented: .trust(1), queued: nil, isDismissing: false, "trust appears after confirm finishes closing")

queue.dismissIf(isTrust)
expect(queue, presented: nil, queued: nil, isDismissing: true, "dismissIf closes matching trust sheet")

queue.present(.signIn(1))
expect(queue, presented: nil, queued: .signIn(1), isDismissing: true, "sign-in waits while trust is closing")

queue.didDismiss()
expect(queue, presented: .signIn(1), queued: nil, isDismissing: false, "sign-in appears after trust finishes closing")

queue.dismiss()
expect(queue, presented: nil, queued: nil, isDismissing: true, "dismiss closes first sign-in sheet")

queue.present(.signIn(2))
expect(queue, presented: nil, queued: .signIn(2), isDismissing: true, "second sign-in waits while first is closing")

queue.didDismiss()
expect(queue, presented: .signIn(2), queued: nil, isDismissing: false, "second sign-in appears after first is gone")

// MARK: Replacing a queued sheet

var replace = SheetQueue<Sheet>()
replace.present(.connection)
expect(replace, presented: .connection, queued: nil, isDismissing: false, "connection is shown before competing requests")

replace.present(.scanner)
expect(replace, presented: nil, queued: .scanner, isDismissing: true, "first waiting request is scanner")

replace.present(.confirm(2))
expect(replace, presented: nil, queued: .confirm(2), isDismissing: true, "second waiting request replaces scanner")

replace.present(.trust(3))
expect(replace, presented: nil, queued: .trust(3), isDismissing: true, "newest waiting request wins")

replace.didDismiss()
expect(replace, presented: .trust(3), queued: nil, isDismissing: false, "only the newest waiting sheet appears")

// MARK: User dismissal

var userClosed = SheetQueue<Sheet>()
userClosed.present(.connection)
expect(userClosed, presented: .connection, queued: nil, isDismissing: false, "connection is shown before user closes it")

check(userClosed.userDismissed() == .connection, "userDismissed returns the sheet the user closed")
expect(userClosed, presented: nil, queued: nil, isDismissing: true, "userDismissed starts waiting for dismissal")

check(userClosed.userDismissed() == nil, "repeated userDismissed returns nil")
expect(userClosed, presented: nil, queued: nil, isDismissing: true, "repeated userDismissed keeps isDismissing true")

userClosed.didDismiss()
expect(userClosed, presented: nil, queued: nil, isDismissing: false, "queue resets after user dismissal finishes")

var appClosed = SheetQueue<Sheet>()
appClosed.present(.scanner)
expect(appClosed, presented: .scanner, queued: nil, isDismissing: false, "scanner is shown before the app closes it")

appClosed.dismiss()
expect(appClosed, presented: nil, queued: nil, isDismissing: true, "app dismiss closes scanner")

check(appClosed.userDismissed() == nil, "userDismissed returns nil when the app already dismissed")
expect(appClosed, presented: nil, queued: nil, isDismissing: true, "userDismissed after app dismiss does not change isDismissing")

appClosed.didDismiss()
expect(appClosed, presented: nil, queued: nil, isDismissing: false, "queue is idle after app dismiss finishes")

// MARK: Canceling queued and non-matching sheets

var cancel = SheetQueue<Sheet>()
cancel.present(.connection)
expect(cancel, presented: .connection, queued: nil, isDismissing: false, "connection is shown before cancel checks")

cancel.present(.scanner)
expect(cancel, presented: nil, queued: .scanner, isDismissing: true, "scanner is queued before dismiss cancels it")

cancel.dismiss()
expect(cancel, presented: nil, queued: nil, isDismissing: true, "dismiss forgets the queued scanner")

cancel.didDismiss()
expect(cancel, presented: nil, queued: nil, isDismissing: false, "nothing appears after canceled queue finishes closing")

var selective = SheetQueue<Sheet>()
selective.present(.connection)
expect(selective, presented: .connection, queued: nil, isDismissing: false, "connection is shown before selective cancel")

selective.dismissIf { $0 == .scanner }
expect(selective, presented: .connection, queued: nil, isDismissing: false, "dismissIf leaves a different presented sheet alone")

selective.present(.scanner)
expect(selective, presented: nil, queued: .scanner, isDismissing: true, "scanner waits before selective cancel")

selective.dismissIf { $0 == .confirm(1) }
expect(selective, presented: nil, queued: .scanner, isDismissing: true, "dismissIf leaves a different queued sheet alone")

selective.dismissIf { $0 == .scanner }
expect(selective, presented: nil, queued: nil, isDismissing: true, "dismissIf cancels the matching queued sheet")

selective.didDismiss()
expect(selective, presented: nil, queued: nil, isDismissing: false, "nothing appears after selective cancel finishes closing")

// MARK: Empty queue guards and reopening

var empty = SheetQueue<Sheet>()
empty.dismiss()
expect(empty, presented: nil, queued: nil, isDismissing: false, "dismiss on an empty queue never sets isDismissing")

empty.dismissIf { _ in true }
expect(empty, presented: nil, queued: nil, isDismissing: false, "dismissIf on an empty queue never sets isDismissing")

check(empty.userDismissed() == nil, "userDismissed on an empty queue returns nil")
expect(empty, presented: nil, queued: nil, isDismissing: false, "userDismissed on an empty queue never sets isDismissing")

var reopened = SheetQueue<Sheet>()
reopened.present(.connection)
expect(reopened, presented: .connection, queued: nil, isDismissing: false, "sheet shows before full close")

reopened.dismiss()
expect(reopened, presented: nil, queued: nil, isDismissing: true, "dismiss starts full close")

reopened.didDismiss()
expect(reopened, presented: nil, queued: nil, isDismissing: false, "didDismiss finishes full close")

reopened.present(.scanner)
expect(reopened, presented: .scanner, queued: nil, isDismissing: false, "present after full close shows at once")

// MARK: Active checks

var active = SheetQueue<Sheet>()
check(!active.isActive { _ in true }, "isActive is false on an empty queue")
expect(active, presented: nil, queued: nil, isDismissing: false, "isActive leaves empty queue unchanged")

active.present(.connection)
check(active.isActive { $0 == .connection }, "isActive is true for the presented sheet")
check(!active.isActive { $0 == .scanner }, "isActive is false for another sheet")
expect(active, presented: .connection, queued: nil, isDismissing: false, "presented sheet remains active")

active.present(.scanner)
check(active.isActive { $0 == .scanner }, "isActive is true for the queued sheet")
check(!active.isActive { $0 == .connection }, "isActive is false for the closing sheet")
expect(active, presented: nil, queued: .scanner, isDismissing: true, "queued sheet waits while closing")

active.dismiss()
check(!active.isActive { $0 == .scanner }, "isActive is false after queued sheet is dismissed")
expect(active, presented: nil, queued: nil, isDismissing: true, "queue finishes closing after dismiss")

active.didDismiss()
check(!active.isActive { _ in true }, "isActive is false after queue finishes closing")
expect(active, presented: nil, queued: nil, isDismissing: false, "queue ends empty and idle")

print("All sheet queue checks passed.")
