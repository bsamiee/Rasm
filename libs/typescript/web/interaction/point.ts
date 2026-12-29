import { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Point = Object.assign(Schema.Struct({ x: Schema.Finite, y: Schema.Finite }), { normalized: ({ x, y }: Pick<DOMPointReadOnly, 'x' | 'y'>, { left, top, width, height }: DOMRectReadOnly) => ({ x: (2 * (x - left)) / width - 1, y: (2 * (y - top)) / height - 1 }) });

type Point = typeof Point.Type;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Point };
