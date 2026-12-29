import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Point = Schema.Struct({ x: Schema.Finite, y: Schema.Finite });

type Point = typeof Point.Type;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Point };
