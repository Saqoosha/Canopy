import Foundation

/// Makes the composer's "Tab" pill clickable: a click accepts the prompt
/// suggestion (a dispatched Tab keydown) and sends it.
///
/// Read on extension 2.1.339: the pill is `[data-suggestion] > kbd` inside the
/// composer's `aria-hidden` mention mirror, which sits under the transparent
/// `contenteditable`. A click on the pill therefore lands on the composer, so
/// it is matched by coordinates against the pill's rect instead of by target.
/// The composer's `onKeyDown` accepts the suggestion on a Tab keydown without
/// checking `isTrusted`.
///
/// The extension hides the pill while the composer lacks focus, so a click that
/// activates the pane or focuses the composer reveals it under the pointer.
/// Only a press on a pill that was already showing counts.
///
/// Mirror clients receive this script too.
enum SuggestionPillScript {
    static let javascript = """
    (function () {
      if (window.__canopySuggestionPill) return;
      window.__canopySuggestionPill = true;
      // The pill under the pointer and its composer, or null. The point must
      // also hit the composer's box, so a menu drawn over the pill keeps its click.
      function pillAt(e) {
        if (e.clientX === undefined) return null;
        for (const pill of document.querySelectorAll('[data-suggestion] kbd')) {
          const r = pill.getBoundingClientRect();
          if (!r.width || e.clientX < r.left || e.clientX > r.right
              || e.clientY < r.top || e.clientY > r.bottom) continue;
          const box = pill.closest('[data-suggestion]').parentElement?.parentElement;
          const composer = box?.querySelector('[contenteditable]');
          if (!composer || !box.contains(document.elementFromPoint(e.clientX, e.clientY))) continue;
          return { pill, composer };
        }
        return null;
      }
      // Activating a pane can focus the page before its mousedown arrives, so the
      // pill can already be there at the press. `timeStamp` is when the press
      // happened, not when it arrived, so that press still predates the focus.
      let focusedAt = -Infinity;
      addEventListener('focus', () => { focusedAt = performance.now(); }, true);
      let armed = false;
      let touch = false;
      addEventListener('pointerdown', (e) => {
        armed = !!pillAt(e) && e.timeStamp > focusedAt;
        touch = e.pointerType === 'touch';
      }, true);
      // Keep the caret from moving (and the phone's keyboard where it is).
      for (const type of ['pointerdown', 'mousedown']) {
        addEventListener(type, (e) => {
          if (armed && pillAt(e)) e.preventDefault();
        }, true);
      }
      addEventListener('click', (e) => {
        const hit = armed ? pillAt(e) : null;
        armed = false;
        if (!hit) return;
        const { composer } = hit;
        const dropKeyboard = touch;
        e.preventDefault();
        e.stopImmediatePropagation();
        composer.dispatchEvent(new KeyboardEvent('keydown', {
          key: 'Tab', code: 'Tab', keyCode: 9, bubbles: true, cancelable: true,
        }));
        if (pointing) { pointing.style.cursor = ''; pointing = null; }
        // The pill shows only on an empty composer, so text there is the
        // accepted suggestion; the send button enables once React renders it.
        // While a turn runs the same button is Stop, so check its label too.
        const deadline = Date.now() + 1000;
        (function send() {
          const button = composer.closest('form')?.querySelector('button[type=submit]');
          if (button && !button.disabled && button.getAttribute('aria-label') === 'Send message'
              && composer.textContent.trim()) {
            button.click();
            // As Canopy Mobile does for Enter: an emptied composer means it was sent.
            if (dropKeyboard) for (const ms of [50, 300]) setTimeout(() => {
              if (document.activeElement === composer && !composer.textContent.trim()) composer.blur();
            }, ms);
          } else if (Date.now() < deadline) {
            setTimeout(send, 16);
          } else {
            console.warn('[canopy] suggestion pill: not sent: '
              + (!composer.textContent.trim() ? 'suggestion not accepted'
                : !button ? 'no submit button' : button.disabled ? 'submit disabled'
                : 'submit is ' + button.getAttribute('aria-label')));
          }
        })();
      }, true);
      // Show a pointer over the pill: the composer on top sets the cursor.
      let pointing = null;
      addEventListener('mousemove', (e) => {
        if (!pointing && !document.querySelector('[data-suggestion]')) return;
        const composer = pillAt(e)?.composer ?? null;
        if (composer === pointing) return;
        if (pointing) pointing.style.cursor = '';
        if (composer) composer.style.cursor = 'pointer';
        pointing = composer;
      }, true);
    })();
    """
}
