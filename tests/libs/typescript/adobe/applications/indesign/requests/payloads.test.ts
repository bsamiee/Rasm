import { assert, it } from '@effect/vitest';
import { RequestPayloads } from '@rasm/indesign/requests/payloads';
import { Result, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ITEMS = ['A', 'B', 'C', 'D', 'E'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeInspect = Schema.decodeUnknownResult(RequestPayloads.Inspect);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { request: { target: '/', slice: { offset: 1, limit: 2 } }, kept: ['B', 'C'] },
    { request: { target: '/', slice: { offset: 3 } }, kept: ['D', 'E'] },
    { request: { target: '/' }, kept: ITEMS },
])('keeps $kept of five items for the inspect request $request', ({ request, kept }) => {
    assert.deepStrictEqual(
        Result.map(decodeInspect(request), ({ slice }) => slice.of(ITEMS)),
        Result.succeed(kept),
    );
});

it.each([
    { slice: { offset: 0, limit: 0 }, partition: 'an empty limit' },
    { slice: { offset: -1 }, partition: 'a negative offset' },
])('refuses an inspect slice with $partition', ({ slice }) => {
    assert.isTrue(Result.isFailure(decodeInspect({ target: '/', slice })));
});
