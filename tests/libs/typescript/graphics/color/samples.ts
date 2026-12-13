import { assert } from '@effect/vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const assertSamples = (actual: ArrayLike<number | null>, expected: readonly (number | null)[], { tolerance, label = 'samples' }: { readonly tolerance: number; readonly label?: string }) => {
    assert.strictEqual(actual.length, expected.length, label);
    expected.forEach((want, channel) => {
        assert.closeTo(actual[channel] ?? Number.NaN, want ?? Number.NaN, tolerance, `${label}[${channel}]`);
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { assertSamples };
