import Foundation

/// Inline image previews for Read tool results.
///
/// The CC extension's webview renderer for the Read tool is `body() { return null }`,
/// so when Claude reads an image the base64 data reaches the webview inside the
/// tool_result block but nothing displays it — VSCode shows only the filename too
/// (the iOS app renders images through its own native UI, not this webview).
///
/// This injected script closes that gap without touching the extension bundle:
///  - listens to the same window.postMessage stream the webview app consumes
///    (live `io_message` events and `get_session_request` response replays),
///  - assigns every image-extension Read tool_use a per-file sequence number the
///    moment it appears, captures base64 image tool_results, and
///  - decorates the "Read <file>" summary rows in the DOM with their images,
///    pairing rows and sequence numbers tail-aligned so the webview evicting
///    old rendered history from the front can't shift the mapping
///    (clicking one opens it in `ImagePopupWindow`).
///
/// Sequence numbers are allocated at tool_use time — before the result is known —
/// so a failed Read or a byte-budget eviction leaves a gap (that row simply stays
/// undecorated) instead of shifting every later thumbnail onto the wrong row.
/// Replay re-deliveries are deduplicated by tool_use_id (no double-count, no seq
/// shift).
///
/// It matches DOM rows by semantics (a `summary` starting with "Read" containing
/// an anchor whose text is the file basename), never by minified identifiers or
/// hashed CSS class names, so extension minification churn between versions
/// doesn't break it. Decoration is idempotent and re-applied by a
/// MutationObserver if React re-renders a row.
enum ImagePreviewScript {
    /// Distance (px) from the bottom within which the CC extension keeps
    /// following new content: its `Vn` in `on(e) < Vn && !po(e)`, measured
    /// 50 on 2.1.333. A thumbnail is up to 180 px tall, so one that grows the
    /// transcript past this without a re-pin stops auto-scroll for good.
    static let followThreshold = 50

    /// How far (in scroll-container heights) from the viewport a thumbnail
    /// loads up front instead of lazily. Must exceed WebKit's own lazy-load
    /// margin, or a lazy image just outside it loads while following and
    /// breaks the follow: measured about 1 container height in WKWebView on
    /// macOS 27.2 (loaded at 300 px / not at 480 px above a 400 px scroller,
    /// 660 / 840 for 800 px). WebKit also defers `data:` URLs when lazy.
    static let nearBandScreens = 2

    static let javascript = """
    (function() {
        'use strict';
        var IMG_EXT = /\\.(png|jpe?g|gif|webp|bmp|avif)$/i;
        // Data-URL byte budget across all captured images. Oldest URLs are
        // dropped past this (their rows just stay undecorated); entries and
        // sequence numbers are kept so later rows still pair correctly.
        var MAX_IMAGE_BYTES = 50 * 1024 * 1024;
        // tool_use_id -> {file, seq, urls: [dataUrl]|null}, in arrival order.
        // Entries persist for the webview's lifetime (each is ~100 bytes once
        // evicted) — that permanence is what keeps seq pairing stable.
        var imageReads = new Map();
        var seqByFile = new Map(); // file basename -> next sequence number
        var totalBytes = 0;
        var hasImages = false;
        var scanScheduled = false;
        var failedKeys = new Set(); // thumbnails whose <img> failed to load — never retried
        var pendingKeys = new Set(); // thumbnails loading, not yet in the DOM
        var FOLLOW_THRESHOLD = \(followThreshold);

        // The CC extension auto-scrolls only while the transcript is within
        // FOLLOW_THRESHOLD of the bottom. A thumbnail grows the transcript
        // outside React, so nothing of the extension's re-pins, and the next
        // message finds the view too far up to follow. So each image loads
        // detached, and only then are the bottom check, the insert and the
        // re-pin done in one synchronous step. Pinning after an attached
        // image grows (on its load, or from a ResizeObserver) loses to any script
        // that reads the layout first, the extension's included.
        //
        // findScrollAncestor does NOT require scrollHeight > clientHeight
        // (unlike ScrollPreserveScript's isScrollable): the container may not
        // be overflowing yet precisely because this image is about to make it
        // overflow (the first image in a short session).
        function warnScrollAncestor(msg, err) {
            try {
                if (window.console && console.warn) {
                    console.warn('[Canopy ImagePreview] ' + msg, err && err.message ? err.message : (err || ''));
                }
            } catch (e) {
                // Intentional: this IS the error reporter of last resort
                // for the getComputedStyle catch below — console.warn
                // itself can throw during the same teardown/detach
                // conditions that make getComputedStyle throw, and there's
                // nowhere higher to escalate to.
            }
        }

        function findScrollAncestor(el) {
            var node = el.parentElement;
            while (node) {
                var oy;
                try {
                    oy = getComputedStyle(node).overflowY;
                } catch (e) {
                    // A candidate silently skipped here is otherwise
                    // indistinguishable from "no scroll ancestor exists" —
                    // warn so a "auto-scroll stopped working" report is
                    // diagnosable, and keep walking so one bad node doesn't
                    // hide a genuine scroll container further up the chain.
                    warnScrollAncestor('getComputedStyle failed while walking for scroll ancestor', e);
                    node = node.parentElement;
                    continue;
                }
                if (oy === 'auto' || oy === 'scroll') return node;
                node = node.parentElement;
            }
            return null;
        }

        function noteToolUse(block) {
            if (!block || block.type !== 'tool_use' || block.name !== 'Read' ||
                !block.input || typeof block.input.file_path !== 'string' ||
                !IMG_EXT.test(block.input.file_path)) return;
            if (imageReads.has(block.id)) return; // replay re-delivery
            var file = block.input.file_path.split('/').pop();
            var seq = seqByFile.get(file) || 0;
            seqByFile.set(file, seq + 1);
            imageReads.set(block.id, { file: file, seq: seq, urls: null });
        }

        function noteToolResult(block) {
            if (!block || block.type !== 'tool_result') return;
            var rec = imageReads.get(block.tool_use_id);
            if (!rec || rec.urls) return; // untracked, or replay duplicate
            // Error results carry string content — leave the row undecorated.
            if (!Array.isArray(block.content)) return;
            var urls = [];
            var malformed = 0;
            for (var i = 0; i < block.content.length; i++) {
                var item = block.content[i];
                if (!item || item.type !== 'image') continue;
                if (item.source && item.source.type === 'base64' &&
                    typeof item.source.media_type === 'string' &&
                    item.source.data) {
                    urls.push('data:' + item.source.media_type + ';base64,' + item.source.data);
                } else if (item.source && item.source.type === 'url' && typeof item.source.url === 'string') {
                    urls.push(item.source.url);
                } else {
                    malformed++;
                }
            }
            if (malformed) {
                console.warn('[Canopy ImagePreview] skipped ' + malformed +
                    ' malformed image item(s) in result for "' + rec.file +
                    '" - stream contract may have changed');
            }
            if (!urls.length) {
                // A tracked image Read whose successful result has no base64
                // image is the signature of a stream-contract change upstream.
                console.warn('[Canopy ImagePreview] image Read "' + rec.file +
                    '" returned no base64 image - stream contract may have changed');
                return;
            }
            rec.urls = urls;
            for (var j = 0; j < urls.length; j++) totalBytes += urls[j].length;
            evictOverBudget();
            hasImages = true;
            scheduleScan();
        }

        function evictOverBudget() {
            if (totalBytes <= MAX_IMAGE_BYTES) return;
            var evicted = 0;
            var freedBytes = 0;
            var iter = imageReads.values();
            for (var e = iter.next(); !e.done && totalBytes > MAX_IMAGE_BYTES; e = iter.next()) {
                var rec = e.value;
                if (!rec.urls) continue;
                for (var i = 0; i < rec.urls.length; i++) {
                    totalBytes -= rec.urls[i].length;
                    freedBytes += rec.urls[i].length;
                }
                rec.urls = null; // already-inserted <img> nodes keep their src
                evicted++;
            }
            console.info('[Canopy ImagePreview] evicted ' + evicted + ' image(s) (~' +
                Math.round(freedBytes / 1048576) + ' MB) over the 50 MB budget');
        }

        function noteMessage(msg) {
            if (!msg || !msg.message || !Array.isArray(msg.message.content)) return;
            var content = msg.message.content;
            if (msg.type === 'assistant') content.forEach(noteToolUse);
            else if (msg.type === 'user') content.forEach(noteToolResult);
        }

        window.addEventListener('message', function(e) {
            var d = e.data;
            if (!d || d.type !== 'from-extension' || !d.message) return;
            var m = d.message;
            if (m.type === 'io_message') noteMessage(m.message);
            else if (m.type === 'response' && m.response && Array.isArray(m.response.messages)) {
                m.response.messages.forEach(noteMessage);
            }
        });

        function scheduleScan() {
            if (scanScheduled) return;
            scanScheduled = true;
            requestAnimationFrame(function() { scanScheduled = false; scan(); });
        }

        function scan() {
            if (!hasImages) return;
            var byFile = new Map(); // file -> Map(seq -> {id, rec})
            imageReads.forEach(function(rec, id) {
                if (!rec.urls) return;
                if (!byFile.has(rec.file)) byFile.set(rec.file, new Map());
                byFile.get(rec.file).set(rec.seq, { id: id, rec: rec });
            });
            if (!byFile.size) return;
            // Collect "Read <file>" anchors in DOM order, per basename.
            var rows = new Map(); // file -> [{summary, ...}]
            var anchors = document.querySelectorAll('summary a');
            for (var i = 0; i < anchors.length; i++) {
                var a = anchors[i];
                if (!byFile.has(a.textContent)) continue;
                var summary = a.closest('summary');
                if (!summary || (summary.textContent || '').indexOf('Read') !== 0) continue;
                if (!rows.has(a.textContent)) rows.set(a.textContent, []);
                rows.get(a.textContent).push(summary);
            }
            // Pair rows and sequence numbers tail-aligned: the LAST anchor for a
            // file pairs with its newest allocated seq. Both sides count every
            // image-extension Read tool_use (successful or not), and the webview
            // only ever evicts rendered history from the FRONT, so aligning from
            // the tail keeps the pairing stable even after old rows disappear.
            // With nothing evicted the offset is 0 (plain k-th <-> seq k).
            rows.forEach(function(list, file) {
                var offset = (seqByFile.get(file) || 0) - list.length;
                if (offset < 0) offset = 0; // more rows than tracked tool_uses
                for (var k = 0; k < list.length; k++) {
                    var hit = byFile.get(file).get(k + offset);
                    if (hit) decorate(list[k], hit.id, hit.rec);
                }
            });
        }

        function decorate(summary, id, rec) {
            var wrap = summary.nextElementSibling;
            if (!wrap || !wrap.hasAttribute('data-canopy-images')) {
                wrap = document.createElement('div');
                wrap.setAttribute('data-canopy-images', '');
                wrap.style.cssText = 'display:flex;flex-wrap:wrap;gap:8px;margin:6px 0 2px 22px;';
                // Its margins grow the transcript too; many rows at once pass the threshold.
                var wc = findScrollAncestor(summary);
                var wasFollowing = isFollowing(wc);
                summary.insertAdjacentElement('afterend', wrap);
                if (wasFollowing) pinToBottom(wc);
            }
            // A row far from both the viewport and the bottom of the transcript
            // (where a following view ends up, even mid-replay) stays lazy, so
            // a mirror attach does not fetch every canopy-asset image. The band
            // is \(nearBandScreens) screens; see nearBandScreens.
            var c = findScrollAncestor(wrap);
            var near = true;
            if (c) {
                var cr = c.getBoundingClientRect(), wr = wrap.getBoundingClientRect();
                var band = \(nearBandScreens) * cr.height;
                var fromEnd = c.scrollHeight - (wr.top - cr.top + c.scrollTop);
                near = (wr.bottom > cr.top - band && wr.top < cr.bottom + band) || fromEnd < cr.height + band;
            }
            for (var j = 0; j < rec.urls.length; j++) {
                addThumbnail(wrap, id + ':' + j, j, rec.urls[j], rec.file, near);
            }
        }

        // Wrap holding lazy thumbnails -> {h: its height when last counted,
        // pending: those not loaded yet}. A lazy image can size after its
        // insert, with no pin of ours in between; several doing so in one frame
        // push the view past the threshold together. That growth is subtracted
        // before judging the distance, per wrap because images on one flex
        // line grow it only once.
        var lazyWraps = new Map();
        function uncountedLazyGrowth(c) {
            var growth = 0;
            lazyWraps.forEach(function(entry, wrap) {
                if (!wrap.isConnected) { lazyWraps.delete(wrap); return; }
                if (!c.contains(wrap)) return;
                var h = wrap.getBoundingClientRect().height;
                growth += h - entry.h;
                entry.h = h;
            });
            return growth;
        }

        function lazySettled(wrap, img) {
            var entry = lazyWraps.get(wrap);
            if (!entry) return;
            entry.pending.delete(img);
            if (!entry.pending.size) lazyWraps.delete(wrap);
        }

        function isFollowing(c) {
            return !!c &&
                (c.scrollHeight - c.clientHeight - c.scrollTop - uncountedLazyGrowth(c)) < FOLLOW_THRESHOLD;
        }

        function pinToBottom(c) {
            c.scrollTop = c.scrollHeight - c.clientHeight;
        }

        function insertInOrder(wrap, img, index) {
            var next = null; // keep a multi-image result in its own order
            for (var n = 0; n < wrap.children.length && !next; n++) {
                if (Number(wrap.children[n].getAttribute('data-canopy-index')) > index) next = wrap.children[n];
            }
            wrap.insertBefore(img, next);
            var entry = lazyWraps.get(wrap); // our own insert is not lazy growth
            if (entry) entry.h = wrap.getBoundingClientRect().height;
        }

        function addThumbnail(wrap, key, index, url, file, near) {
            if (failedKeys.has(key) || pendingKeys.has(key)) return;
            for (var i = 0; i < wrap.children.length; i++) {
                if (wrap.children[i].getAttribute('data-canopy-key') === key) return;
            }
            var img = document.createElement('img');
            img.setAttribute('data-canopy-key', key);
            img.setAttribute('data-canopy-index', String(index));
            img.alt = file;
            img.tabIndex = 0;
            img.setAttribute('role', 'button');
            img.setAttribute('aria-label', 'View ' + file + ' full size');
            img.style.cssText = 'max-width:280px;max-height:180px;border-radius:6px;'
                + 'border:1px solid var(--vscode-widget-border, rgba(0,0,0,0.12));'
                + 'cursor:zoom-in;display:block;';
            if (near) {
                img.addEventListener('load', function() {
                    pendingKeys.delete(key);
                    // React re-rendered the row while this loaded: the rescan
                    // builds a new wrap and comes back here.
                    if (!wrap.isConnected) { scheduleScan(); return; }
                    var c = findScrollAncestor(wrap);
                    var following = isFollowing(c);
                    insertInOrder(wrap, img, index);
                    if (following) pinToBottom(c);
                }, { once: true });
            } else {
                img.loading = 'lazy';
            }
            img.addEventListener('error', function() {
                pendingKeys.delete(key);
                console.warn('[Canopy ImagePreview] thumbnail failed to load: ' + file);
                failedKeys.add(key); // stop the remove -> observer -> re-add retry loop
                img.remove();
            }, { once: true });
            img.addEventListener('click', function(ev) {
                ev.stopPropagation();
                openImage(url, file);
            });
            // Tells Swift which image the native context menu is for, so it can
            // add "Open in Preview" (SessionWKWebView.willOpenMenu).
            img.addEventListener('contextmenu', function() {
                try {
                    window.webkit.messageHandlers.canopyLink.postMessage({type: 'imageContextMenu', url: url, file: file});
                } catch (err) {
                    console.error('[Canopy ImagePreview] could not report context menu image: ' + (err && err.message));
                }
            });
            img.addEventListener('keydown', function(ev) {
                if (ev.key === 'Enter' || ev.key === ' ') {
                    ev.preventDefault();
                    ev.stopPropagation();
                    openImage(url, file);
                }
            });
            if (near) {
                pendingKeys.add(key);
                img.src = url;
                return;
            }
            // A cached image takes its size at once even when lazy, so check
            // and re-pin around the insert here too.
            var c = findScrollAncestor(wrap);
            var following = isFollowing(c);
            insertInOrder(wrap, img, index);
            img.src = url;
            if (following) pinToBottom(c);
            // If it sizes later instead, re-pin then.
            var entry = lazyWraps.get(wrap);
            if (!entry) lazyWraps.set(wrap, entry = { h: 0, pending: new Set() });
            entry.h = wrap.getBoundingClientRect().height;
            entry.pending.add(img);
            img.addEventListener('load', function() {
                var lc = findScrollAncestor(img);
                if (isFollowing(lc)) pinToBottom(lc);
                lazySettled(wrap, img);
            }, { once: true });
            img.addEventListener('error', function() { lazySettled(wrap, img); }, { once: true });
        }

        // A native window, not an in-page overlay: an overlay is bounded by
        // this pane's webview, so with several panes open it could barely
        // enlarge anything. See ImagePopupWindow.swift.
        function openImage(url, file) {
            try {
                window.webkit.messageHandlers.canopyLink.postMessage({type: 'openImage', url: url, file: file});
            } catch (err) {
                console.error('[Canopy ImagePreview] could not open image window: ' + (err && err.message));
            }
        }

        // Only mutations that touch a Read row (or our own wrapper) warrant a
        // rescan — streaming text updates elsewhere in the chat must not
        // trigger per-frame full scans in long sessions.
        function touchesReadRow(mutation) {
            var t = mutation.target;
            if (t && t.nodeType === 1 && t.closest && t.closest('summary')) return true;
            var lists = [mutation.addedNodes, mutation.removedNodes];
            for (var l = 0; l < 2; l++) {
                for (var i = 0; i < lists[l].length; i++) {
                    var n = lists[l][i];
                    if (n.nodeType !== 1) continue;
                    if (n.matches('summary') || n.hasAttribute('data-canopy-images')) return true;
                    if (n.querySelector('summary') || n.querySelector('[data-canopy-images]')) return true;
                }
            }
            return false;
        }

        function startObserver() {
            new MutationObserver(function(mutations) {
                if (!hasImages) return;
                for (var i = 0; i < mutations.length; i++) {
                    if (touchesReadRow(mutations[i])) { scheduleScan(); return; }
                }
            }).observe(document.body, { childList: true, subtree: true });
        }
        if (document.body) startObserver();
        else document.addEventListener('DOMContentLoaded', startObserver);
    })();
    """
}
