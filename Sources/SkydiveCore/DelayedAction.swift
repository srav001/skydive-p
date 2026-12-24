import Dispatch

/// One deadline per owner. Dropping it removes the scheduled wakeup, even
/// for a recording limit or a voice-session timeout many minutes away.
@MainActor
package final class DelayedAction {
    private let timer = DispatchSource.makeTimerSource(queue: .main)

    package init(after delay: Duration, _ action: @escaping @MainActor () -> Void) {
        let due = ContinuousClock.now + delay
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // Dispatch can wake early. Never expire a session or turn a tap
            // into a hold before its continuous-clock deadline.
            let remaining = due - .now
            if remaining > .zero {
                timer.schedule(deadline: .now() + remaining / .seconds(1))
                return
            }
            timer.cancel()
            action()
        }
        timer.schedule(deadline: .now() + max(0, delay / .seconds(1)))
        timer.activate()
    }

    isolated deinit { timer.cancel() }
}
