import { Array, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Direction = keyof typeof DIRECTIONS;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIRECTIONS = { LTR: { level: 0, start: 'left', end: 'right' }, RTL: { level: 1, start: 'right', end: 'left' } } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Direction = Object.assign(Schema.Literals(Struct.keys(DIRECTIONS)), {
    ofLevel: (level: number): Direction => (level % 2 === 0 ? 'LTR' : 'RTL'),
    level: (direction: Direction) => DIRECTIONS[direction].level,
    toPhysical: (direction: Direction, edge: 'start' | 'end') => DIRECTIONS[direction][edge],
    toVisual: <A>(direction: Direction, start: A, end: A): readonly [left: A, right: A] => (DIRECTIONS[direction].level === 0 ? [start, end] : [end, start]),
    reorder: <S extends readonly unknown[]>(direction: Direction, items: S) => (DIRECTIONS[direction].level === 0 ? items : Array.reverse(items)),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Direction };
