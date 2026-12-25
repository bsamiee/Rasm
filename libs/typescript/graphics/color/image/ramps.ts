import { Array } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const ramps = Array.flatMap(
    Array.makeBy(256, (step) => 1 - step / 255),
    (level) =>
        [
            [level, 0, 0],
            [0, level, 0],
            [0, 0, level],
            [level, level, level],
        ] as const,
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ramps };
