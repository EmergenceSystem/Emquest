// Pure helpers (no DOM) for the evidence summary: cited extractive summary
// text, source refs, and [n] linkification.

/* Cited extractive summary: the server-chosen evidence sentences, in order,
 * with the [n] citation written once at the end of each run of sentences that
 * share a source ("S1 S2 [1] S3 [2]"). Stops before exceeding maxSentences or
 * maxChars, but always keeps at least the first entry. */
export function summaryText(entries, { maxSentences = 6, maxChars = 700 } = {}) {
  const groups = [];
  let count = 0;
  let chars = 0;
  for (const e of entries || []) {
    const text = String(e.text || '').trim();
    if (!text) continue;
    const add = text.length + (count ? 1 : 0);
    if (count > 0 && (count >= maxSentences || chars + add > maxChars)) break;
    const last = groups[groups.length - 1];
    if (last && last.n === e.n) last.parts.push(text);
    else groups.push({ n: e.n, parts: [text] });
    count++;
    chars += add;
  }
  return groups.map((g) => `${g.parts.join(' ')} [${g.n}]`).join(' ');
}

export function refs(entries) {
  const byN = new Map();
  for (const e of entries) {
    if (byN.has(e.n)) continue;
    const ok = typeof e.url === 'string' && /^https?:\/\//i.test(e.url);
    byN.set(e.n, { n: e.n, title: e.title || '', url: ok ? e.url : null });
  }
  return [...byN.values()].sort((a, b) => a.n - b.n);
}

export const attr = (s) =>
  s.replace(/&/g, '&amp;').replace(/"/g, '&quot;').replace(/</g, '&lt;')
    .replace(/>/g, '&gt;').replace(/'/g, '&#39;');

export function linkify(escapedHtml, refList) {
  const urls = new Map(refList.filter((r) => r.url).map((r) => [r.n, r.url]));
  return escapedHtml.replace(/\[(\d+)\]/g, (m, k) => {
    const url = urls.get(Number(k));
    return url
      ? `<a class="syn-ref" href="${attr(url)}" target="_blank" rel="noopener noreferrer">[${k}]</a>`
      : m;
  });
}

if (typeof window !== 'undefined') {
  window.EmquestEvidence = { summaryText, refs, linkify, attr };
}
