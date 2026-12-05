import { Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIRECTIONS = {
    LTR: {
        start: 'left',
        end: 'right',
        step: 1,
        toLeftFraction: (fraction: number) => fraction,
        toVisual: <A>(preceding: A, following: A): readonly [left: A, right: A] => [preceding, following],
    },
    RTL: {
        start: 'right',
        end: 'left',
        step: -1,
        toLeftFraction: (fraction: number) => 1 - fraction,
        toVisual: <A>(preceding: A, following: A): readonly [left: A, right: A] => [following, preceding],
    },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Direction = Object.assign(Schema.Literals(Struct.keys(DIRECTIONS)), {
    toPhysical: (direction: keyof typeof DIRECTIONS, edge: 'start' | 'end') => DIRECTIONS[direction][edge],
    toLeftFraction: (direction: keyof typeof DIRECTIONS, fraction: number) => DIRECTIONS[direction].toLeftFraction(fraction),
    toVisual: <A>(direction: keyof typeof DIRECTIONS, preceding: A, following: A) => DIRECTIONS[direction].toVisual(preceding, following),
    step: (direction: keyof typeof DIRECTIONS, index: number) => index + DIRECTIONS[direction].step,
});
type Direction = typeof Direction.Type;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Direction };
