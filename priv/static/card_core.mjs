// Pure helpers (no DOM) for the recipe card. All site text is escaped; the
// source link is emitted only for http(s) URLs.

export const escHtml = (s) =>
  String(s ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;').replace(/'/g, '&#39;');

function stepsHtml(steps) {
  const lis = (Array.isArray(steps) ? steps : []).map((s) => {
    const text = typeof s === 'string' ? s : (s && s.text) || '';
    const title = s && typeof s === 'object' && s.title ? `<b>${escHtml(s.title)}</b> ` : '';
    return `<li>${title}${escHtml(text)}</li>`;
  });
  return lis.length ? `<ol>${lis.join('')}</ol>` : '';
}

function host(url) {
  try { return new URL(url).host; } catch { return ''; }
}

export function recipeHtml(card, T = (s) => s) {
  if (!card) return '';
  const meta = [];
  if (card.yield) meta.push(escHtml(card.yield));
  if (card.prep_time) meta.push(`${escHtml(T('prep'))} ${escHtml(card.prep_time)}`);
  if (card.cook_time) meta.push(`${escHtml(T('cook'))} ${escHtml(card.cook_time)}`);
  if (card.total_time) meta.push(`${escHtml(T('total'))} ${escHtml(card.total_time)}`);

  const ings = (card.ingredients || []).map((i) => `<li>${escHtml(i)}</li>`).join('');
  const sections = Array.isArray(card.sections) ? card.sections : [];
  const steps = sections.length
    ? sections.map((s) => `<h4>${escHtml(s.name)}</h4>${stepsHtml(s.steps)}`).join('')
    : stepsHtml(card.steps);

  const url = typeof card.url === 'string' && /^https?:\/\//i.test(card.url) ? card.url : null;
  const label = url ? (host(url) || card.site || '') : '';
  const src = url
    ? `<div class="rc-src">${escHtml(T('source'))}: <a href="${escHtml(url)}" rel="noopener noreferrer" target="_blank">${escHtml(label)}</a></div>`
    : '';

  return `<div class="rc-label">${escHtml(T('recipe')).toUpperCase()}</div>`
    + `<h3 class="rc-name">${escHtml(card.name)}</h3>`
    + (meta.length ? `<div class="rc-meta">${meta.join(' · ')}</div>` : '')
    + `<div class="rc-cols"><div class="rc-ings"><h4>${escHtml(T('ingredients'))}</h4><ul>${ings}</ul></div>`
    + `<div class="rc-steps"><h4>${escHtml(T('steps'))}</h4>${steps}</div></div>`
    + src;
}

if (typeof window !== 'undefined') {
  window.EmquestCard = { recipeHtml, escHtml };
}
