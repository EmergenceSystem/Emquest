import { test } from 'node:test';
import assert from 'node:assert/strict';
import { recipeHtml } from '../../priv/static/card_core.mjs';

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
