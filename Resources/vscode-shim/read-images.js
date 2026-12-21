"use strict";

// The extension drops the images from every `Read` result it hands the page (CC 2.1.353), and
// Canopy's thumbnails need them. This keeps each one off the CLI's own output until the page's
// copy of that result passes by. `ReplayImages.swift` does the same for a reopened conversation.

const MAX_KEPT = 50;
const kept = new Map();

function keepImages(line) {
  if (!line.includes('"type":"image"') || !line.includes('"tool_result"')) return;
  let frame;
  try { frame = JSON.parse(line); } catch { return; }
  if (frame?.type !== "user" || frame.parent_tool_use_id || !Array.isArray(frame.message?.content)) return;
  for (const block of frame.message.content) {
    if (block?.type !== "tool_result" || !Array.isArray(block.content)) continue;
    const images = block.content.filter((item) => item?.type === "image");
    if (images.length) kept.set(block.tool_use_id, images);
  }
  while (kept.size > MAX_KEPT) kept.delete(kept.keys().next().value);
}

// Wraps `push`, not a `data` listener: a listener would start the stream before the extension reads it.
function tapReadImages(stdout) {
  if (typeof stdout?.push !== "function") return;
  const origPush = stdout.push;
  let parts = [];
  stdout.push = function (chunk) {
    if (chunk != null) {
      const bytes = typeof chunk === "string" ? Buffer.from(chunk) : Buffer.from(chunk.buffer, chunk.byteOffset, chunk.byteLength);
      let start = 0;
      let newline;
      while ((newline = bytes.indexOf(0x0a, start)) !== -1) {
        parts.push(bytes.subarray(start, newline));
        keepImages(Buffer.concat(parts).toString("utf8"));
        parts = [];
        start = newline + 1;
      }
      // Copied: the stream may reuse the chunk's memory.
      if (start < bytes.length) parts.push(Buffer.from(bytes.subarray(start)));
    }
    return origPush.apply(this, arguments);
  };
}

function restoreReadImages(message) {
  const io = message?.message;
  const frame = io?.message;
  if (kept.size === 0 || io?.type !== "io_message" || frame?.type !== "user" || !Array.isArray(frame.message?.content)) return message;
  let changed = false;
  const content = frame.message.content.map((block) => {
    const images = block?.type === "tool_result" ? kept.get(block.tool_use_id) : undefined;
    if (!images) return block;
    kept.delete(block.tool_use_id);
    if (!Array.isArray(block.content) || block.content.some((item) => item?.type === "image")) return block;
    changed = true;
    return { ...block, content: [...block.content, ...images] };
  });
  if (!changed) return message;
  return { ...message, message: { ...io, message: { ...frame, message: { ...frame.message, content } } } };
}

module.exports = { tapReadImages, restoreReadImages };
