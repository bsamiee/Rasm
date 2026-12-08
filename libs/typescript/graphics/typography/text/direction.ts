import { Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Direction = keyof typeof DIRECTIONS;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIRECTIONS = {
    LTR: { level: 0, start: 'left', end: 'right', step: 1, toLeftFraction: (fraction: number) => fraction, toVisual: <A>(preceding: A, following: A): readonly [left: A, right: A] => [preceding, following] },
    RTL: { level: 1, start: 'right', end: 'left', step: -1, toLeftFraction: (fraction: number) => 1 - fraction, toVisual: <A>(preceding: A, following: A): readonly [left: A, right: A] => [following, preceding] },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Direction = Object.assign(Schema.Literals(Struct.keys(DIRECTIONS)), {
    ofLevel: (level: number): Direction => (level % 2 === 0 ? 'LTR' : 'RTL'),
    level: (direction: Direction) => DIRECTIONS[direction].level,
    toPhysical: (direction: Direction, edge: 'start' | 'end') => DIRECTIONS[direction][edge],
    toLeftFraction: (direction: Direction, fraction: number) => DIRECTIONS[direction].toLeftFraction(fraction),
    toVisual: <A>(direction: Direction, preceding: A, following: A) => DIRECTIONS[direction].toVisual(preceding, following),
    step: (direction: Direction, index: number) => index + DIRECTIONS[direction].step,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Direction };
