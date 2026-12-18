import { Array } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const deviations = (actual: ArrayLike<number | null>, expected: readonly (number | null)[], tolerance: number) =>
    Array.makeBy(Math.max(actual.length, expected.length), (index) => ({ index, got: actual[index], want: expected[index] })).filter(({ got, want }) => got !== want && (typeof got !== 'number' || typeof want !== 'number' || !(Math.abs(got - want) <= tolerance)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { deviations };
