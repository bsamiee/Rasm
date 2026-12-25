import { Schema } from 'effect';
import type { PanSession } from 'motion-dom';

// --- [VALUES] --------------------------------------------------------------------------

const PAUSE = 100;

const Axis = {
    Point: Schema.Struct({ x: Schema.Finite, y: Schema.Finite }),
    Limits: Schema.Struct({ minimum: Schema.optionalKey(Schema.Finite), maximum: Schema.optionalKey(Schema.Finite) }),
    origin: { x: 0, y: 0 },
    both: <A>(f: (axis: 'x' | 'y') => A): { readonly x: A; readonly y: A } => ({ x: f('x'), y: f('y') }),
    thrown: ({ history }: PanSession, { timeStamp }: Event, velocity: { readonly x: number; readonly y: number }) => (timeStamp - (history.at(-1)?.timestamp ?? timeStamp) > PAUSE ? { x: 0, y: 0 } : velocity),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Axis };
