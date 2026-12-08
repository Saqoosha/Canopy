import Foundation

/// Makes the composer's "Tab" pill clickable: a click accepts the prompt
/// suggestion, as pressing Tab does, and sends it.
///
/// The extension renders the pill as `[data-suggestion] > kbd` inside the
/// composer's `aria-hidden` mention mirror, which sits under the transparent
/// `contenteditable`. A click on the pill therefore lands on the composer, and
/// `pointer-events:auto` on the pill does not change that. So the click is
/// matched by coordinates against the pill's rect instead of by target.
///
/// The composer's React `onKeyDown` accepts the suggestion on a Tab keydown and
/// checks only `isComposing`/`keyCode 229` and the modifier keys, not
/// `isTrusted` (read on 2.1.339), so a dispatched keydown works.
///
/// Mirror clients receive this script too. Canopy Mobile also injects its own
/// target-based handler after the mirror's scripts; this one runs first and
/// `stopImmediatePropagation` keeps the phone from sending a second Tab.
enum SuggestionPillScript {
    static let javascript = """
    (function () {
      if (window.__canopySuggestionPill) return;
      window.__canopySuggestionPill = true;
      function pillAt(e) {
        if (e.clientX === undefined) return null;
        for (const kbd of document.querySelectorAll('[data-suggestion] kbd')) {
          const r = kbd.getBoundingClientRect();
          if (r.width && e.clientX >= r.left && e.clientX <= r.right
              && e.clientY >= r.top && e.clientY <= r.bottom) return kbd;
        }
        return null;
      }
      // Keep the caret from moving (and the phone's keyboard where it is).
      for (const type of ['pointerdown', 'mousedown']) {
        addEventListener(type, (e) => {
          if (pillAt(e)) { e.preventDefault(); e.stopImmediatePropagation(); }
        }, true);
      }
      addEventListener('click', (e) => {
        const pill = pillAt(e);
        if (!pill) return;
        const composer = pill.closest('[data-suggestion]').parentElement?.parentElement
          ?.querySelector('[contenteditable]');
        if (!composer) return;
        e.preventDefault();
        e.stopImmediatePropagation();
        const text = pill.previousElementSibling?.textContent?.trim();
        composer.dispatchEvent(new KeyboardEvent('keydown', {
          key: 'Tab', code: 'Tab', keyCode: 9, bubbles: true, cancelable: true,
        }));
        // Send it. The submit button stays disabled until React has rendered
        // the accepted text, so wait for that rather than for a fixed time.
        const deadline = Date.now() + 1000;
        (function send() {
          const button = composer.closest('form')?.querySelector('button[type=submit]');
          if (button && !button.disabled && composer.textContent.trim() === text) {
            button.click();
          } else if (Date.now() < deadline) {
            requestAnimationFrame(send);
          } else {
            console.log('[canopy] suggestion pill: accepted but could not send');
          }
        })();
      }, true);
      // Show a pointer over the pill: the composer on top sets the cursor.
      addEventListener('mousemove', (e) => {
        const c = e.target.closest?.('[contenteditable]');
        if (c) c.style.cursor = pillAt(e) ? 'pointer' : '';
      }, true);
    })();
    """
}
