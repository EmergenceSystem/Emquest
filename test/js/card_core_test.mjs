import { test } from 'node:test';
import assert from 'node:assert/strict';
import { recipeHtml, cardHtml } from '../../priv/static/card_core.mjs';

const CARD = {
  kind: 'recipe', name: 'Tarte aux fraises', ingredients: ['500 g fraises', '1 pate'],
  steps: [{ text: 'Etaler.' }, { text: 'Garnir.', title: 'Garniture' }, { text: 'Cuire.' }],
  yield: '4 portions', prep_time: '15 min', cook_time: '30 min',
  url: 'https://www.marmiton.org/r/1', site: 'www.marmiton.org',
};

test('full card renders name, ingredients, steps, meta, source', () => {
  const h = recipeHtml(CARD);
  assert.match(h, /Tarte aux fraises/);
  assert.equal((h.match(/<li>/g) || []).length, 5);
  assert.match(h, /4 portions · prep 15 min · cook 30 min/);
  assert.match(h, /<a href="https:\/\/www\.marmiton\.org\/r\/1" rel="noopener noreferrer" target="_blank">www\.marmiton\.org<\/a>/);
});

test('sections render h4 headings', () => {
  const h = recipeHtml({ ...CARD, sections: [{ name: 'Pate', steps: [{ text: 'Petrir.' }] }, { name: 'Creme', steps: [{ text: 'Fouetter.' }] }] });
  assert.match(h, /<h4>Pate<\/h4>/);
  assert.match(h, /<h4>Creme<\/h4>/);
  assert.doesNotMatch(h, /Etaler/);
});

test('site text is escaped', () => {
  const x = '<script>alert(1)</script>"';
  const h = recipeHtml({ ...CARD, name: x, ingredients: [x], steps: [{ text: x }] });
  assert.doesNotMatch(h, /<script/);
  assert.match(h, /&lt;script&gt;/);
  assert.match(h, /&quot;/);
});

test('non-http url yields no link', () => {
  assert.doesNotMatch(recipeHtml({ ...CARD, url: 'javascript:alert(1)' }), /<a /);
});

test('missing optional fields leave no empty separators', () => {
  const h = recipeHtml({ ...CARD, yield: undefined, prep_time: undefined, cook_time: undefined, total_time: '1 h' });
  assert.match(h, /rc-meta">total 1 h</);
  assert.doesNotMatch(recipeHtml({ kind: 'recipe', name: 'X', ingredients: ['a'], steps: [{ text: 'b' }] }), /rc-meta/);
});

const HOWTO = {
  kind: 'howto', name: 'Comment assembler un ordinateur', total_time: '4 h',
  supplies: ['Pate thermique'], tools: ['Tournevis', 'Lampe'],
  steps: [{ text: 'Ouvrir.', title: 'Boitier' }, { text: 'Fixer.' }],
  url: 'https://fr.wikihow.com/assembler-un-ordinateur', site: 'fr.wikihow.com',
};
const tr = { tutorial: 'tuto', supplies: 'materiel', tools: 'outils', steps: 'etapes', total: 'total', source: 'source' };
const T = (k) => tr[k] || k;

test('cardHtml dispatches on kind', () => {
  assert.equal(cardHtml(CARD), recipeHtml(CARD));
  assert.match(cardHtml(HOWTO, T), /rc-label">TUTO</);
  assert.match(cardHtml({ ...CARD, kind: undefined }), /RECIPE/);
  assert.equal(cardHtml(null), '');
});

test('howto card: supplies, tools sub-heading, steps, total time, source', () => {
  const h = cardHtml(HOWTO, T);
  assert.match(h, /Comment assembler un ordinateur/);
  assert.match(h, /rc-meta">total 4 h</);
  assert.match(h, /<h4>materiel<\/h4><ul><li>Pate thermique<\/li><\/ul><h5>outils<\/h5><ul><li>Tournevis<\/li><li>Lampe<\/li><\/ul>/);
  assert.match(h, /<h4>etapes<\/h4><ol><li><b>Boitier<\/b> Ouvrir\.<\/li><li>Fixer\.<\/li><\/ol>/);
  assert.match(h, /<a href="https:\/\/fr\.wikihow\.com\/assembler-un-ordinateur"/);
  assert.doesNotMatch(h, /rc-solo/);
});

test('howto card: tools only is titled tools, without sub-heading', () => {
  const h = cardHtml({ ...HOWTO, supplies: undefined }, T);
  assert.match(h, /<h4>outils<\/h4><ul><li>Tournevis<\/li><li>Lampe<\/li><\/ul>/);
  assert.doesNotMatch(h, /<h5>/);
});

test('howto card without supplies or tools has no empty column', () => {
  const h = cardHtml({ ...HOWTO, supplies: undefined, tools: [], total_time: undefined }, T);
  assert.doesNotMatch(h, /rc-ings/);
  assert.doesNotMatch(h, /materiel|outils/);
  assert.doesNotMatch(h, /rc-meta/);
  assert.match(h, /rc-cols rc-solo/);
  assert.match(h, /rc-steps/);
});

test('howto card escapes step titles, supplies and name', () => {
  const x = '<img src=x onerror=alert(1)>"';
  const h = cardHtml({ ...HOWTO, name: x, supplies: [x], tools: [x], steps: [{ title: x, text: x }] }, T);
  assert.doesNotMatch(h, /<img/);
  assert.match(h, /&lt;img/);
  assert.match(h, /&quot;/);
});

// --- spec-sheet card ---------------------------------------------------------

const FACTS = {
  kind: 'facts', name: 'Ferrari F40', url: 'https://fr.wikipedia.org/wiki/Ferrari_F40',
  sources: [{ n: 1, name: 'Wikipédia', url: 'https://fr.wikipedia.org/wiki/Ferrari_F40' },
            { n: 2, name: 'Wikidata', url: 'https://www.wikidata.org/wiki/Q1' }],
  sections: [
    { rows: [{ label: 'Marque', values: [{ text: 'Ferrari', sources: [1, 2] }] }] },
    { name: 'Dimensions', rows: [
      { label: 'Longueur', values: [{ text: '4 430 mm', sources: [1] }, { text: '4 358 mm', sources: [2] }] },
    ] },
  ],
};
const trf = { 'spec sheet': 'fiche technique', sources: 'sources' };
const TF = (k) => trf[k] || k;

test('facts card renders label, name link, sections, rows, citations and sources', () => {
  const h = cardHtml(FACTS, TF);
  assert.match(h, /rc-label">FICHE TECHNIQUE</);
  assert.match(h, /<h3 class="rc-name"><a href="https:\/\/fr\.wikipedia\.org\/wiki\/Ferrari_F40"[^>]*>Ferrari F40<\/a><\/h3>/);
  assert.equal((h.match(/<table /g) || []).length, 2);
  assert.match(h, /<caption>Dimensions<\/caption>/);
  assert.equal((h.match(/<caption>/g) || []).length, 1);
  assert.match(h, /<th scope="row">Marque<\/th><td>Ferrari<sup class="rc-cite"><a href="https:\/\/fr\.wikipedia\.org\/wiki\/Ferrari_F40"[^>]*>\[1\]<\/a><\/sup><sup class="rc-cite"><a href="https:\/\/www\.wikidata\.org\/wiki\/Q1"[^>]*>\[2\]<\/a><\/sup><\/td>/);
  assert.match(h, /4 430 mm<sup[^>]*>.*?\[1\].*?<\/sup> · 4 358 mm<sup[^>]*>.*?\[2\].*?<\/sup>/);
  assert.match(h, /rc-src">sources: 1\. <a [^>]*>Wikipédia<\/a> · 2\. <a [^>]*>Wikidata<\/a>/);
});

test('facts card escapes label, value, section name, title and source name', () => {
  const x = '<script>alert(1)</script>"';
  const h = cardHtml({
    kind: 'facts', name: x, url: 'https://x.example/a',
    sources: [{ n: 1, name: x, url: 'https://x.example/a' }],
    sections: [{ name: x, rows: [{ label: x, values: [{ text: x, sources: [1] }] }] }],
  }, TF);
  assert.doesNotMatch(h, /<script/);
  assert.match(h, /&lt;script&gt;/);
  assert.match(h, /&quot;/);
});

test('facts card: non-http source urls give no link', () => {
  const h = cardHtml({
    ...FACTS, url: 'javascript:alert(1)',
    sources: [{ n: 1, name: 'Wikipédia', url: 'javascript:alert(2)' }, { n: 2, name: 'Wikidata', url: 'data:text/html,x' }],
  }, TF);
  assert.doesNotMatch(h, /<a /);
  assert.doesNotMatch(h, /javascript:|data:text/);
  assert.match(h, /\[1\]/);
});

test('facts card with a citation of an unknown source stays a plain marker', () => {
  const h = cardHtml({ ...FACTS, sources: [] }, TF);
  assert.match(h, /Ferrari<sup class="rc-cite">\[1\]<\/sup>/);
  assert.doesNotMatch(h, /<a href="https:\/\/www\.wikidata/);
  assert.doesNotMatch(h, /rc-src/);
});

test('facts card with zero sections renders only the header', () => {
  const h = cardHtml({ kind: 'facts', name: 'Vide', sections: [] }, TF);
  assert.match(h, /Vide/);
  assert.doesNotMatch(h, /<table|rc-src|undefined|null/);
  assert.doesNotMatch(cardHtml({ kind: 'facts' }, TF), /undefined|null/);
  assert.doesNotMatch(cardHtml({ kind: 'facts', name: 'X', sections: [null, { rows: null }, { rows: [{ label: 'a', values: null }] }] }, TF), /undefined|null/);
});
