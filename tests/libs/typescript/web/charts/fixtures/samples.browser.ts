import { Array } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const samples = (count: number) => Array.makeBy(count, (index) => ({ load: (index * 61.8) % 100, latency: 20 + ((index * 38.2) % 60) + index / count, region: index % 2 === 0 ? 'East' : 'West' }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { samples };
