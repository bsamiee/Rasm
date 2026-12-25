import { Array, DateTime } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const quotes = (market: string, level: number, count = 90) => Array.makeBy(count, (index) => ({ at: DateTime.toDateUtc(DateTime.makeUnsafe({ year: 2026, month: 12, day: 24, hour: 9, second: index })), price: level + Math.sin(index / 7) * 3 + Math.sin(index / 2.3), market }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { quotes };
