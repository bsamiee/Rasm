// --- [OPERATIONS] ----------------------------------------------------------------------

const deviations = (actual: ArrayLike<number | null>, expected: readonly (number | null)[], tolerance: number) =>
    Array.from({ length: Math.max(actual.length, expected.length) }, (_, index) => ({ index, got: actual[index], want: expected[index] })).filter(
        ({ index, got, want }) => index >= Math.min(actual.length, expected.length) || (got !== want && (typeof got !== 'number' || typeof want !== 'number' || !(Math.abs(got - want) <= tolerance))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { deviations };
