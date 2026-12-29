import type { Record } from 'effect';
import type { Point } from '#/point';

// --- [VALUES] --------------------------------------------------------------------------

const arrowDirection: Record.ReadonlyRecord<string, Point> = { ArrowUp: { x: 0, y: -1 }, ArrowDown: { x: 0, y: 1 }, ArrowLeft: { x: -1, y: 0 }, ArrowRight: { x: 1, y: 0 } };

// --- [EXPORTS] -------------------------------------------------------------------------

export { arrowDirection };
