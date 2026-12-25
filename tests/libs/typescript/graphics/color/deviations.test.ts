import { assert, it } from 'vitest';
import { deviations } from '#/deviations';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { fault: 'a value past the tolerance', actual: [1, 2.5], expected: [1, 2], found: [{ index: 1, got: 2.5, want: 2 }] },
    { fault: 'a value that is no number', actual: [Number.NaN], expected: [1], found: [{ index: 0, got: Number.NaN, want: 1 }] },
    { fault: 'a missing channel read as zero', actual: [0], expected: [null], found: [{ index: 0, got: 0, want: null }] },
    { fault: 'no value where one is expected', actual: [], expected: [1], found: [{ index: 0, got: undefined, want: 1 }] },
    { fault: 'a value past the expected ones', actual: [1, 1], expected: [1], found: [{ index: 1, got: 1, want: undefined }] },
])('reports $fault', ({ actual, expected, found }) => {
    assert.deepStrictEqual(deviations(actual, expected, 0.25), found);
});

it('accepts a value on the tolerance and an equal missing channel', () => {
    assert.deepStrictEqual(deviations([1.25, null], [1, null], 0.25), []);
});
