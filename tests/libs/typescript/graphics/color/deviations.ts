// --- [OPERATIONS] ----------------------------------------------------------------------

const deviations = (actual: ArrayLike<number | null>, expected: readonly (number | null)[], tolerance: number) =>
    Array.from({ length: Math.max(actual.length, expected.length) }, (_, index) => ({ index, actualValue: actual[index], expectedValue: expected[index] })).filter(
        ({ index, actualValue, expectedValue }) => index >= Math.min(actual.length, expected.length) || (actualValue !== expectedValue && (typeof actualValue !== 'number' || typeof expectedValue !== 'number' || !(Math.abs(actualValue - expectedValue) <= tolerance))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { deviations };
