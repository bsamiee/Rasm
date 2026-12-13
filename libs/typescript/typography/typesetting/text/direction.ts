import { Array, Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type TextDirection = keyof typeof DIRECTIONS;

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIRECTIONS = { LTR: { level: 0, start: 'left', end: 'right' }, RTL: { level: 1, start: 'right', end: 'left' } } as const;

// --- [MODELS] --------------------------------------------------------------------------

const TextDirection = Object.assign(Schema.Literals(Struct.keys(DIRECTIONS)), {
    ofLevel: (level: number): TextDirection => (level % 2 === 0 ? 'LTR' : 'RTL'),
    level: (direction: TextDirection) => DIRECTIONS[direction].level,
    toPhysical: (direction: TextDirection, edge: 'start' | 'end') => DIRECTIONS[direction][edge],
    toVisual: <A>(direction: TextDirection, start: A, end: A): readonly [left: A, right: A] => (DIRECTIONS[direction].level === 0 ? [start, end] : [end, start]),
    reorder: <S extends readonly unknown[]>(direction: TextDirection, items: S) => (DIRECTIONS[direction].level === 0 ? items : Array.reverse(items)),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextDirection };
