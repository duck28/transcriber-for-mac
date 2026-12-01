import AppKit
import SwiftUI

/// Reports only user scrolling, so new text, preview replacements and window resizing cannot resume following.
struct TranscriptScrollObserver: NSViewRepresentable {
    var onScroll: (Bool) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView(frame: .zero)
        view.onScroll = onScroll
        return view
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.onScroll = onScroll
    }

    final class ObserverView: NSView {
        var onScroll: ((Bool) -> Void)?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            // Unlike bounds changes, this notification distinguishes user input from layout and scrollTo.
            // It also covers legacy mouse wheels that have no willStart/didEnd live-scroll notifications.
            NotificationCenter.default.addObserver(self, selector: #selector(userScrolled(_:)),
                                                   name: NSScrollView.didLiveScrollNotification, object: nil)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        deinit { NotificationCenter.default.removeObserver(self) }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        @objc private func userScrolled(_ notification: Notification) {
            guard let scrollView = notification.object as? NSScrollView,
                  scrollView === enclosingScrollView,
                  let document = scrollView.documentView else { return }

            let clip = scrollView.contentView
            var end = clip.bounds
            // Ask AppKit for the actual bottom position, including safe-area/control-bar insets.
            end.origin.y = document.isFlipped
                ? document.frame.maxY + clip.contentInsets.bottom
                : document.frame.minY - clip.bounds.height - clip.contentInsets.bottom
            end = clip.constrainBoundsRect(end)
            let isAtEnd = document.isFlipped
                ? clip.bounds.minY >= end.minY - 1
                : clip.bounds.minY <= end.minY + 1
            onScroll?(isAtEnd)
        }
    }
}
