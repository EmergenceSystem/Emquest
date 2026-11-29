// Pure helpers (no DOM) for the in-browser summariser: prompt building,
// grounding of the model output against the evidence, cited fallback, refs.

const SYSTEM =
  'You summarise search evidence. Using ONLY the numbered sentences, write one paragraph ' +
  'that answers the query. The first sentence names the subject. Short sentences, one fact ' +
  'per sentence. Cite sources inline as [n]. Do not invent facts. If the sentences do not ' +
  'answer the query, say the evidence is insufficient.';

const norm = (s) => s.normalize('NFD').replace(/\p{M}/gu, '').toLowerCase();
const numNorm = (s) => s.replace(',', '.');

export function buildMessages(query, entries, lang) {
  const system = lang && lang !== 'en' ? `${SYSTEM} Write the answer in ${lang}.` : SYSTEM;
  const lines = entries.map((e) => `[${e.n}] ${e.text}`).join('\n');
  return [
    { role: 'system', content: system },
    { role: 'user', content: `Query: ${query}\n\nEvidence:\n${lines}` },
  ];
}

export function ground(text, entries, lang) {
  const known = new Set(entries.map((e) => e.n));
  const evText = entries.map((e) => e.text).join(' ');
  const evNums = new Set((evText.match(/\d+(?:[.,]\d+)?/g) || []).map(numNorm));
  const evNorm = norm(evText + ' ' + entries.map((e) => e.title || '').join(' '));

  const cleaned = text.replace(/\s*\[(\d+)\]/g, (m, k) => (known.has(Number(k)) ? m : ''));
  const sentences = cleaned.split(/(?<=[.!?])\s+/).map((s) => s.trim()).filter(Boolean);

  const kept = sentences.filter((s) => {
    const bare = s.replace(/\[\d+\]/g, ' ');
    for (const n of bare.match(/\d+(?:[.,]\d+)?/g) || []) {
      if (!evNums.has(numNorm(n))) return false;
    }
    if (lang === 'fr') {
      const words = bare.match(/[\p{L}][\p{L}'’-]*/gu) || [];
      for (const w of words.slice(1)) {
        if (/^\p{Lu}/u.test(w) && w.replace(/[^\p{L}]/gu, '').length >= 3 && !evNorm.includes(norm(w))) {
          return false;
        }
      }
    }
    return true;
  });
  return kept.join(' ');
}

export function fallbackText(entries, max = 3) {
  return entries.slice(0, max).map((e) => `${e.text} [${e.n}]`).join(' ');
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
