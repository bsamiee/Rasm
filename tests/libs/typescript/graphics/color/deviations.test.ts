import { assert, it } from 'vitest';
import { deviations } from '#/deviations';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { fault: 'a value past the tolerance', actual: [1, 2.5], expected: [1, 2], reported: [{ index: 1, actualValue: 2.5, expectedValue: 2 }] },
    { fault: 'a value that is no number', actual: [Number.NaN], expected: [1], reported: [{ index: 0, actualValue: Number.NaN, expectedValue: 1 }] },
    { fault: 'a missing channel read as zero', actual: [0], expected: [null], reported: [{ index: 0, actualValue: 0, expectedValue: null }] },
    { fault: 'no value where one is expected', actual: [], expected: [1], reported: [{ index: 0, actualValue: undefined, expectedValue: 1 }] },
    { fault: 'a value past the expected ones', actual: [1, 1], expected: [1], reported: [{ index: 1, actualValue: 1, expectedValue: undefined }] },
])('reports $fault', ({ actual, expected, reported }) => {
    assert.deepStrictEqual(deviations(actual, expected, 0.25), reported);
});

it('accepts a value on the tolerance and an equal missing channel', () => {
    assert.deepStrictEqual(deviations([1.25, null], [1, null], 0.25), []);
});
