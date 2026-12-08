import { Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Direction = keyof typeof DIRECTIONS;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIRECTIONS = {
    LTR: { level: 0, start: 'left', end: 'right', toVisual: <A>(start: A, end: A): readonly [left: A, right: A] => [start, end] },
    RTL: { level: 1, start: 'right', end: 'left', toVisual: <A>(start: A, end: A): readonly [left: A, right: A] => [end, start] },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Direction = Object.assign(Schema.Literals(Struct.keys(DIRECTIONS)), {
    ofLevel: (level: number): Direction => (level % 2 === 0 ? 'LTR' : 'RTL'),
    level: (direction: Direction) => DIRECTIONS[direction].level,
    toPhysical: (direction: Direction, edge: 'start' | 'end') => DIRECTIONS[direction][edge],
    toVisual: <A>(direction: Direction, start: A, end: A) => DIRECTIONS[direction].toVisual(start, end),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Direction };
