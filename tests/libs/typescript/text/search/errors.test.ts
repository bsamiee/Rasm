import { assert, it } from '@effect/vitest';
import { SearchError } from '@rasm/search/errors';
import { Array, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { query: '   ', candidates: [], message: 'No file' },
    { query: 'item', candidates: Array.makeBy(10, (index) => `item-${index}`), message: 'No file matching item, nearest: item-0, item-1, item-2, item-3, item-4, item-5, item-6, item-7, and 2 more' },
    { query: 'zzz', candidates: Array.makeBy(8, (index) => `alpha-${index}`), message: 'No file matching zzz, candidates: alpha-0, alpha-1, alpha-2, alpha-3, alpha-4, alpha-5, alpha-6, and alpha-7' },
    { query: 'zzz', candidates: Array.makeBy(9, (index) => `alpha-${index}`), message: 'No file matching zzz, none of 9 candidates is near' },
])('words a refused query as $message', ({ query, candidates, message }) => {
    assert.strictEqual(SearchError.of({ _tag: 'Missing' }, 'file', undefined, { query, candidates }).message, message);
});

it('lists a hundred candidates and counts the others when there was no query', () => {
    const names = Array.makeBy(102, (index) => `entry-${index}`);
    assert.strictEqual(SearchError.of({ _tag: 'Ambiguous' }, 'entry', undefined, { candidates: names }).message, `Multiple entry, candidates: ${names.slice(0, 100).join(', ')}, and 2 more`);
});

it.each([
    { limits: { candidates: 2 }, query: undefined, listing: 'candidates: entry-0, entry-1, and 7 more' },
    { limits: { nearest: 1 }, query: 'entry', listing: 'nearest: entry-0 and 8 more' },
    { limits: { nearest: 9 }, query: 'zzz', listing: 'candidates: entry-0, entry-1, entry-2, entry-3, entry-4, entry-5, entry-6, entry-7, and entry-8' },
])('lists as many names as $limits allows, for a query of $query', ({ limits, query, listing }) => {
    const error = SearchError.of({ _tag: 'Missing' }, 'entry', undefined, { query, candidates: Array.makeBy(9, (index) => `entry-${index}`), limits });
    assert.isTrue(error.message.endsWith(`, ${listing}`), error.message);
});

it('words an error stated without a message as it decodes', () => {
    const error = Schema.decodeSync(SearchError.Json)({ _tag: 'SearchError', reason: { _tag: 'Missing' }, subject: 'layer', query: 'back', candidates: ['background', 'foreground'] });
    assert.instanceOf(error, SearchError);
    assert.strictEqual(error.message, 'No layer matching back, nearest: background');
});

it('keeps the failure behind a refused name as its cause', () => {
    const cause = new Error('closed');
    assert.strictEqual(SearchError.from({ _tag: 'Missing' }, 'document', { query: 'draft' })(cause).cause, cause);
});
