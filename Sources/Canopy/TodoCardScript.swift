import Foundation

/// Draws the session's todo list as one card above the composer, in place of a
/// new list in the conversation at every `TodoWrite`. It decides nothing: the
/// host sends `canopy_todo` (`TodoTracker.frame`) and the card shows that.
///
/// Injected at document start, so its listener runs before the extension's and
/// can keep the message from it.
enum TodoCardScript {
    static let javascript = """
    (function () {
      if (window.__canopyTodoCard) return;
      window.__canopyTodoCard = true;
      let state = null;
      let card = null;
      let open = true;
      addEventListener('message', (e) => {
        if (e.data?.type !== 'from-extension' || e.data.message?.type !== 'canopy_todo') return;
        e.stopImmediatePropagation();
        state = e.data.message;
        draw();
      });

      const CSS = `
        :is([class^="turn_"], [class*=" turn_"]) > [class*="timelineMessage_"]:has([class*="todoListContainer_"]) { display: none !important; }
        #canopy-todo { box-sizing: border-box; width: 100%; margin: 0 0 10px; padding: 12px 14px;
          border: 1px solid rgba(0,0,0,.12); border-radius: 12px; background: #fff;
          font-size: 13px; line-height: 20px; color: #1f1f1e; }
        #canopy-todo button { all: unset; box-sizing: border-box; display: flex; width: 100%;
          justify-content: space-between; font-weight: 500; cursor: pointer; }
        #canopy-todo button:focus-visible { outline: 2px solid #8a8984; outline-offset: 2px; border-radius: 4px; }
        #canopy-todo button span { display: flex; gap: 6px; color: #73726c; font-weight: 400; font-variant-numeric: tabular-nums; }
        #canopy-todo ul { list-style: none; margin: 6px 0 0; padding: 0; max-height: 30vh; overflow-y: auto; }
        #canopy-todo li { display: flex; gap: 9px; align-items: flex-start; padding: 3px 0; color: #73726c; }
        #canopy-todo li.in_progress { color: #1f1f1e; }
        #canopy-todo li div { min-width: 0; overflow-wrap: anywhere; }
        #canopy-todo svg { flex: none; width: 14px; height: 14px; margin-top: 3px; }
        #canopy-todo button[aria-expanded="false"] svg { transform: rotate(-90deg); }
        #canopy-todo.working li.in_progress svg { animation: canopy-todo-spin 1s linear infinite; }
        @keyframes canopy-todo-spin { to { transform: rotate(360deg); } }
        @media (prefers-reduced-motion: reduce) { #canopy-todo.working li.in_progress svg { animation: none; } }`;
      const ICON = {
        completed: ['Completed', '<circle cx="7" cy="7" r="6.5" fill="#6b6a65"/><path d="M4.2 7.2l2 2 3.6-4" fill="none" stroke="#fff" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round"/>'],
        in_progress: ['In progress', '<circle cx="7" cy="7" r="5.8" fill="none" stroke="#d6d5cf" stroke-width="1.3"/><path d="M7 1.2a5.8 5.8 0 0 1 5.8 5.8" fill="none" stroke="#55544f" stroke-width="1.3" stroke-linecap="round"/>'],
        pending: ['Pending', '<circle cx="7" cy="7" r="5.8" fill="none" stroke="#8a8984" stroke-width="1.2" stroke-dasharray="2.6 1.95"/>'],
      };

      function build() {
        const el = document.createElement('div');
        el.id = 'canopy-todo';
        el.innerHTML = '<button type="button">Todo<span><b style="font-weight:inherit"></b><svg viewBox="0 0 14 14" aria-hidden="true"><path d="M3.5 5.2L7 8.8l3.5-3.6" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round"/></svg></span></button><ul></ul>';
        el.querySelector('button').addEventListener('click', () => { open = !open; draw(); });
        return el;
      }

      function draw() {
        if (!state?.items.length) { card?.remove(); return; }
        card ??= build();
        card.classList.toggle('working', state.working);
        card.querySelector('b').textContent = state.items.filter((i) => i.status === 'completed').length + ' / ' + state.items.length;
        card.querySelector('button').setAttribute('aria-expanded', String(open));
        const list = card.querySelector('ul');
        list.hidden = !open;
        const key = JSON.stringify(state.items);
        if (list.dataset.key !== key) {
          list.dataset.key = key;
          list.replaceChildren(...state.items.map((item) => {
            const kind = ICON[item.status] ? item.status : 'pending';
            const li = document.createElement('li');
            li.className = kind;
            li.innerHTML = '<svg viewBox="0 0 14 14" role="img" aria-label="' + ICON[kind][0] + '">' + ICON[kind][1] + '</svg><div></div>';
            li.lastChild.textContent = item.text;
            return li;
          }));
        }
        place();
      }

      // Into the block over the bottom of the conversation that holds the composer. The
      // webview pads the conversation by this block's height, card included.
      function place() {
        const messages = document.querySelector('[class*="messagesContainer_"]');
        let block = messages && document.querySelector('form [contenteditable]');
        while (block && block.parentElement !== messages.parentElement) block = block.parentElement;
        if (block && card.parentElement !== block) block.prepend(card);
      }

      addEventListener('DOMContentLoaded', () => {
        const style = document.createElement('style');
        style.textContent = CSS;
        document.head.append(style);
        // The composer may not be there yet, and React may rebuild it.
        new MutationObserver(() => {
          if (state?.items.length && !card?.isConnected) draw();
        }).observe(document.body, { childList: true, subtree: true });
      });
    })();
    """
}
