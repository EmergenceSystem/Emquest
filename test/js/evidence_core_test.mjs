import { test } from 'node:test';
import assert from 'node:assert/strict';
import { summaryText, refs, linkify } from '../../priv/static/evidence_core.mjs';

const E = [
  { n: 1, text: 'La tour Eiffel mesure 324 mètres.', url: 'https://example.org/a?x=1&y=2', title: 'Tour Eiffel', source: 'wiki' },
  { n: 1, text: 'Elle a ouvert en 1889.', url: 'https://example.org/a?x=1&y=2', title: 'Tour Eiffel', source: 'wiki' },
  { n: 2, text: 'Gustave Eiffel was an engineer.', url: 'javascript:alert(1)', title: 'Bio', source: 'x' },
  { n: 3, text: 'Third fact.', url: 'http://example.org/c', title: 'C', source: 'y' },
  { n: 4, text: 'Fourth fact.', url: 'https://example.org/d', title: 'D', source: 'z' },
];

test('summaryText groups consecutive same-source sentences', () => {
  assert.equal(
    summaryText([{ n: 1, text: 'A.' }, { n: 1, text: 'B.' }, { n: 2, text: 'C.' }]),
    'A. B. [1] C. [2]');
  assert.equal(summaryText(E.slice(0, 3)),
    'La tour Eiffel mesure 324 mètres. Elle a ouvert en 1889. [1] Gustave Eiffel was an engineer. [2]');
});

test('summaryText caps sentences', () => {
  assert.equal(summaryText(E, { maxSentences: 2 }),
    'La tour Eiffel mesure 324 mètres. Elle a ouvert en 1889. [1]');
  assert.equal(summaryText(E).split('[').length - 1, 4);
});

test('summaryText caps chars but keeps first entry', () => {
  assert.equal(summaryText([{ n: 1, text: 'A.' }, { n: 2, text: 'B.' }, { n: 3, text: 'C.' }], { maxChars: 5 }),
    'A. [1] B. [2]');
  assert.equal(summaryText([{ n: 1, text: 'A very long first sentence.' }, { n: 2, text: 'B.' }], { maxChars: 3 }),
    'A very long first sentence. [1]');
});

test('summaryText of empty list is empty', () => {
  assert.equal(summaryText([]), '');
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
