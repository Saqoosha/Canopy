import Foundation

/// Shows the session's current todo list as one card above the composer, in
/// place of a new list in the conversation at every `TodoWrite`.
///
/// The conversation's rows are hidden, not removed: the card reads the last
/// one. Read on extension 2.1.353: each row holds a `todoListContainer_` with
/// one `li` per item, whose checkbox is checked when done and indeterminate
/// while in progress. The webview sets those as properties, after inserting
/// the row, so they are read a moment after the mutation.
///
/// A list Claude abandoned goes away: a prompt sent after it was answered
/// without a new list. `TodoProgress.afterTurn` is the sidebar's side of it.
///
/// Mirror clients receive this script too.
enum TodoCardScript {
    static let javascript = """
    (function () {
      if (window.__canopyTodoCard) return;
      window.__canopyTodoCard = true;
      const LIST = '[class*="todoListContainer_"]';
      const style = document.createElement('style');
      style.textContent = `
        [class*="timelineMessage_"]:has(${LIST}) { display: none !important; }
        #canopy-todo { box-sizing: border-box; width: 100%; margin: 0 0 10px; padding: 12px 14px;
          border: 1px solid rgba(0,0,0,.12); border-radius: 12px; background: #fff;
          font-size: 13px; line-height: 20px; color: #1f1f1e; }
        #canopy-todo button { all: unset; box-sizing: border-box; display: flex; width: 100%;
          justify-content: space-between; font-weight: 500; cursor: pointer; }
        #canopy-todo button:focus-visible { outline: 2px solid #8a8984; outline-offset: 2px; border-radius: 4px; }
        #canopy-todo button span { display: flex; gap: 6px; color: #73726c; font-weight: 400; font-variant-numeric: tabular-nums; }
        #canopy-todo ul { list-style: none; margin: 6px 0 0; padding: 0; max-height: 30vh; overflow-y: auto; }
        #canopy-todo li { display: flex; gap: 9px; align-items: flex-start; padding: 3px 0; color: #73726c; }
        #canopy-todo li.active { color: #1f1f1e; }
        #canopy-todo li div { min-width: 0; overflow-wrap: anywhere; }
        #canopy-todo svg { flex: none; width: 14px; height: 14px; margin-top: 3px; }
        #canopy-todo button[aria-expanded="false"] svg { transform: rotate(-90deg); }
        #canopy-todo:not(.idle) li.active svg { animation: canopy-todo-spin 1s linear infinite; }
        @keyframes canopy-todo-spin { to { transform: rotate(360deg); } }
        @media (prefers-reduced-motion: reduce) { #canopy-todo:not(.idle) li.active svg { animation: none; } }`;
      document.head.append(style);

      const ICON = {
        done: '<circle cx="7" cy="7" r="6.5" fill="#6b6a65"/><path d="M4.2 7.2l2 2 3.6-4" fill="none" stroke="#fff" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round"/>',
        active: '<circle cx="7" cy="7" r="5.8" fill="none" stroke="#d6d5cf" stroke-width="1.3"/><path d="M7 1.2a5.8 5.8 0 0 1 5.8 5.8" fill="none" stroke="#55544f" stroke-width="1.3" stroke-linecap="round"/>',
        pending: '<circle cx="7" cy="7" r="5.8" fill="none" stroke="#8a8984" stroke-width="1.2" stroke-dasharray="2.6 1.95"/>',
      };
      const LABEL = { done: 'Completed', active: 'In progress', pending: 'Pending' };

      const card = document.createElement('div');
      card.id = 'canopy-todo';
      const header = document.createElement('button');
      header.type = 'button';
      const right = document.createElement('span');
      right.innerHTML = '<b style="font-weight:inherit"></b><svg viewBox="0 0 14 14" aria-hidden="true"><path d="M3.5 5.2L7 8.8l3.5-3.6" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round"/></svg>';
      const count = right.firstChild;
      header.append('Todo', right);
      const list = document.createElement('ul');
      card.append(header, list);
      let open = true;
      let shown = '';
      header.addEventListener('click', () => { open = !open; apply(); });
      function apply() {
        list.hidden = !open;
        header.setAttribute('aria-expanded', String(open));
      }
      apply();

      function lastList() {
        const lists = document.querySelectorAll(LIST);
        return lists[lists.length - 1];
      }

      // Only a turn the user started counts; a background task's notice does not.
      function promptedAfter(last) {
        const turns = [...document.querySelectorAll('[class^="turn_"], [class*=" turn_"]')];
        const own = turns.findIndex((t) => t.contains(last));
        return own >= 0 && turns.slice(own + 1).some((t) => t.querySelector('[class*="userMessage_"]'));
      }

      function isIdle() {
        if (!document.querySelector('form button[type=submit][aria-label="Send message"]')) return false;
        return ![...document.querySelectorAll('[class*="visuallyHidden_"]')]
          .some((e) => /^Claude is (working|thinking)/.test(e.textContent));
      }

      // Idle for a second, since a prompt just sent is on screen before the turn starts.
      // Remembered, so the next turn does not bring the list back.
      let idleSince = 0;
      let staleKey = '';
      function isStale(last, key) {
        if (!promptedAfter(last)) { idleSince = 0; staleKey = ''; return false; }
        if (key === staleKey) return true;
        if (!isIdle()) { idleSince = 0; return false; }
        if (!idleSince) idleSince = Date.now();
        if (Date.now() - idleSince < 1000) { setTimeout(render, 1050); return false; }
        staleKey = key;
        return true;
      }

      function read(last) {
        if (!last) return [];
        return [...last.querySelectorAll('li')].map((li) => {
          const box = li.querySelector('input');
          return { text: li.textContent.trim(), state: box?.checked ? 'done' : box?.indeterminate ? 'active' : 'pending' };
        });
      }

      // The block over the bottom of the conversation that holds the composer. The
      // webview pads the conversation by this block's height, card included.
      function composerBlock() {
        const messages = document.querySelector('[class*="messagesContainer_"]');
        let el = document.querySelector('form [contenteditable]');
        while (el && el.parentElement !== messages?.parentElement) el = el.parentElement;
        return messages ? el : null;
      }

      function render() {
        const last = lastList();
        const items = read(last);
        const key = JSON.stringify(items);
        const done = items.filter((i) => i.state === 'done').length;
        const block = done < items.length && !isStale(last, key) ? composerBlock() : null;
        if (!block) { if (card.isConnected) card.remove(); return; }
        card.classList.toggle('idle', isIdle());
        if (key !== shown) {
          shown = key;
          count.textContent = done + ' / ' + items.length;
          list.replaceChildren(...items.map((item) => {
            const li = document.createElement('li');
            li.className = item.state;
            li.innerHTML = '<svg viewBox="0 0 14 14" role="img" aria-label="' + LABEL[item.state] + '">' + ICON[item.state] + '</svg>';
            const text = document.createElement('div');
            text.textContent = item.text;
            li.append(text);
            return li;
          }));
        }
        if (card.parentElement !== block) block.prepend(card);
      }

      // Not requestAnimationFrame: it stops while the pane is hidden.
      let timer = 0;
      new MutationObserver(() => {
        if (!timer) timer = setTimeout(() => { timer = 0; render(); }, 100);
      }).observe(document.body, { childList: true, subtree: true });
      render();
    })();
    """
}
