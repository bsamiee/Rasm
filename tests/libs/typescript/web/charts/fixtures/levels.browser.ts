import { DateTime } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const levels = (ticks: number, days: Readonly<Record<string, number | null>>) => ({ ticks, rows: Object.entries(days).map(([at, level]) => ({ at: DateTime.toDateUtc(DateTime.makeUnsafe(at)), level })) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { levels };
