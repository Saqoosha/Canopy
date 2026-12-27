import Foundation

/// Submits text in a pane's page the way its composer does (`type_message`), so the page itself
/// shows it as queued, offers to edit or remove it, and hands it to a running turn.
///
/// It calls the page's own `send` and never touches the composer, so a half-typed draft stays. The
/// session object is reached from the composer through React's props, by property names the
/// extension's minifier keeps (`send`, `heldPrompts`). When an update moves them, the answer is
/// `failed`. A change in what `send` takes would not be noticed (written against 2.1.358).
enum PanePromptScript {
    /// The body of an async function with one argument, `text`.
    /// The label, because the page's rename fields are text boxes too. `cancelParkedDialogs: false`
    /// keeps an open question open. `expandMentions: false`, because `@browser` and `@terminal:` in
    /// text from another program would open a tab or attach the terminal's contents.
    /// `send` ends once the CLI has the text, or later when it must connect or start the CLI first.
    static let body = """
    const composer = document.querySelector('[role="textbox"][aria-label="Message input"]');
    if (!composer) return 'no composer';
    const key = Object.keys(composer).find((k) => k.startsWith('__reactFiber$'));
    for (let fiber = key && composer[key]; fiber; fiber = fiber.return) {
      for (const value of Object.values(fiber.memoizedProps ?? {})) {
        if (typeof value?.send !== 'function' || !value.heldPrompts) continue;
        const options = { canEdit: true, cancelParkedDialogs: false, expandMentions: false };
        const sent = (async () => value.send(text, [], false, { kind: 'human' }, options))()
          .then(() => 'sent', (error) => `send failed: ${error}`);
        return Promise.race([sent, new Promise((done) => setTimeout(done, 8000, 'pending'))]);
      }
    }
    return 'no session';
    """

    static func outcome(_ answer: Any?) -> TypedMessages.Outcome {
        switch answer as? String {
        case "sent": .typed
        case let why? where ["no composer", "no session"].contains(why): .failed("the page did not take it (\(why))")
        // `send` also fails when the person takes the text back, and then nobody may send it again.
        default: .unknown
        }
    }
}

/// `type_message` requests waiting for the GUI to say what became of them. The daemon has no pages.
@MainActor
enum TypedMessages {
    enum Outcome: Equatable {
        case typed
        /// Nothing was sent, and nothing will be.
        case failed(String)
        /// The text may be in, so sending it another way could say it twice.
        case unknown

        /// The params of `message_typed`, beside `id`.
        var wire: [String: Any] {
            switch self {
            case .typed: ["typed": true]
            case .failed(let why): ["failure": why]
            case .unknown: [:]
            }
        }

        init(wire: [String: Any]) {
            if wire["typed"] as? Bool == true { self = .typed }
            else if let why = wire["failure"] as? String { self = .failed(why) }
            else { self = .unknown }
        }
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
