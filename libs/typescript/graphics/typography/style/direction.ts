import { Schema, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Side = 'left' | 'right';
type Edge = 'start' | 'end';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STARTS = { LTR: 'left', RTL: 'right' } as const satisfies Record<string, Side>;

// --- [MODELS] --------------------------------------------------------------------------

const Direction = Object.assign(Schema.Literals(Struct.keys(STARTS)).annotate({ description: 'Inline direction, LTR starting at the left edge, RTL at the right edge' }), {
    physical: (direction: keyof typeof STARTS, edge: Edge): Side => ((edge === 'start') === (STARTS[direction] === 'left') ? 'left' : 'right'),
    logical: (direction: keyof typeof STARTS, side: Side): Edge => (side === STARTS[direction] ? 'start' : 'end'),
    fromLeft: (direction: keyof typeof STARTS, fraction: number) => (STARTS[direction] === 'left' ? fraction : 1 - fraction),
    visual: <A>(direction: keyof typeof STARTS, preceding: A, following: A): readonly [left: A, right: A] => (STARTS[direction] === 'left' ? [preceding, following] : [following, preceding]),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Direction };
