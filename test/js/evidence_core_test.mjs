import { test } from 'node:test';
import assert from 'node:assert/strict';
import { buildMessages, ground, fallbackText, refs, linkify } from '../../priv/static/evidence_core.mjs';

const E = [
  { n: 1, text: 'La tour Eiffel mesure 324 mètres.', url: 'https://example.org/a?x=1&y=2', title: 'Tour Eiffel', source: 'wiki' },
  { n: 1, text: 'Elle a ouvert en 1889.', url: 'https://example.org/a?x=1&y=2', title: 'Tour Eiffel', source: 'wiki' },
  { n: 2, text: 'Gustave Eiffel was an engineer.', url: 'javascript:alert(1)', title: 'Bio', source: 'x' },
  { n: 3, text: 'Third fact.', url: 'http://example.org/c', title: 'C', source: 'y' },
  { n: 4, text: 'Fourth fact.', url: 'https://example.org/d', title: 'D', source: 'z' },
];

test('buildMessages numbers evidence lines', () => {
  const m = buildMessages('tour', E.slice(0, 2), 'en');
  assert.equal(m.length, 2);
  assert.equal(m[0].role, 'system');
  assert.match(m[0].content, /^You summarise search evidence\./);
  assert.ok(!m[0].content.includes('Write the answer in'));
  assert.equal(m[1].role, 'user');
  assert.equal(m[1].content,
    'Query: tour\n\nEvidence:\n[1] La tour Eiffel mesure 324 mètres.\n[1] Elle a ouvert en 1889.');
});

test('buildMessages asks for lang when not en', () => {
  const m = buildMessages('tour', E, 'fr');
  assert.match(m[0].content, /Write the answer in fr\.$/);
});

test('ground keeps grounded sentence', () => {
  const t = 'La tour Eiffel mesure 324 mètres [1]. Elle a ouvert en 1889 [1].';
  assert.equal(ground(t, E, 'fr'), t);
});

test('ground drops invented number', () => {
  const out = ground('La tour mesure 324 mètres [1]. Elle pèse 7300 tonnes [1].', E, 'en');
  assert.equal(out, 'La tour mesure 324 mètres [1].');
});

test('ground drops unknown proper noun in fr only', () => {
  const t = 'La tour est célèbre. Elle fut visitée par Napoléon.';
  assert.equal(ground(t, E, 'fr'), 'La tour est célèbre.');
  assert.equal(ground(t, E, 'en'), t);
  assert.equal(ground('Elle est belle. Gustave Eiffel fut ingénieur.', E, 'fr'),
    'Elle est belle. Gustave Eiffel fut ingénieur.');
});

test('ground strips unknown citations', () => {
  assert.equal(ground('La tour mesure 324 mètres [9].', E, 'fr'), 'La tour mesure 324 mètres.');
});

test('ground returns empty when nothing kept', () => {
  assert.equal(ground('Il y a 999 choses.', E, 'en'), '');
});

test('fallbackText cites three', () => {
  assert.equal(fallbackText(E), 'La tour Eiffel mesure 324 mètres. [1] Elle a ouvert en 1889. [1] Gustave Eiffel was an engineer. [2]');
  assert.equal(fallbackText([]), '');
});

test('refs keeps only http(s) urls', () => {
  const r = refs(E);
  assert.deepEqual(r.map(x => x.n), [1, 2, 3, 4]);
  assert.equal(r[0].url, 'https://example.org/a?x=1&y=2');
  assert.equal(r[1].url, null);
  assert.equal(r[2].url, 'http://example.org/c');
  assert.equal(r[1].title, 'Bio');
});

test('linkify links refs with url and escapes it', () => {
  const out = linkify('Fact [1].', refs(E));
  assert.equal(out, 'Fact <a class="syn-ref" href="https://example.org/a?x=1&amp;y=2" target="_blank" rel="noopener noreferrer">[1]</a>.');
});

test('linkify ignores refs without url', () => {
  assert.equal(linkify('Fact [2] and [7].', refs(E)), 'Fact [2] and [7].');
});
