import Foundation

/// Submits text in a pane's page the way its composer does (`type_message`), so the page itself
/// shows it as queued, offers to edit or remove it, and hands it to a running turn.
///
/// It calls the page's own `send` and never touches the composer, so a half-typed draft stays. The
/// session object is reached from the composer through React's props: five levels up in extension
/// 2.1.358. Only property names are relied on (`send`, `heldPrompts`), which its minifier keeps.
/// When an update moves them, `noSession` comes back and the caller falls back to `send_message`.
enum PanePromptScript {
    enum Outcome: String {
        case sent
        /// The page's own `send` failed.
        case refused
        /// The page has no composer yet, or its attributes changed.
        case noComposer = "no-composer"
        case noSession = "no-session"
    }

    /// The body of an async function with one argument, `text`.
    /// `cancelParkedDialogs: false`: typing may dismiss a question on screen, this must not.
    /// A `send` still going after 2 s has put the text on the page, where the person can see it.
    static let body = """
    const composer = document.querySelector('[role="textbox"][contenteditable]');
    if (!composer) return 'no-composer';
    const key = Object.keys(composer).find((k) => k.startsWith('__reactFiber$'));
    for (let fiber = key && composer[key]; fiber; fiber = fiber.return) {
      for (const value of Object.values(fiber.memoizedProps ?? {})) {
        if (typeof value?.send !== 'function' || !value.heldPrompts) continue;
        const sent = value.send(text, [], false, { kind: 'human' }, { canEdit: true, cancelParkedDialogs: false })
          .then(() => 'sent', () => 'refused');
        return Promise.race([sent, new Promise((done) => setTimeout(done, 2000, 'sent'))]);
      }
    }
    return 'no-session';
    """
}

/// `type_message` requests waiting for the GUI to say what became of them. The daemon has no pages.
@MainActor
enum TypedMessages {
    enum Outcome: Equatable {
        case typed
        /// Nothing was sent, and nothing will be.
        case failed(String)
        /// No answer came. The text may be in, so sending it another way could say it twice.
        case unknown
    }

    private static var waiters: [String: (Outcome) -> Void] = [:]

    /// `done` runs once.
    static func wait(id: String, timeout: Duration = .seconds(10), done: @escaping (Outcome) -> Void) {
        waiters[id] = done
        Task {
            try? await Task.sleep(for: timeout)
            finish(id: id, .unknown)
        }
    }

    static func finish(id: String, _ outcome: Outcome) {
        waiters.removeValue(forKey: id)?(outcome)
    }
}
