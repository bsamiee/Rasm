import { Schema } from 'effect';
import type { Html } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

const Pattern = Schema.Literals(['container-transform', 'fade-through', 'layout', 'shared-axis']);

const Direction = Schema.Literals(['forward', 'backward']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const TransitionPattern = Object.assign(Pattern, {
    Direction,
    between: (from: number, to: number): readonly (typeof Direction.Type)[] => (from === to ? [] : [to > from ? 'forward' : 'backward']),
    style: (pattern: typeof Pattern.Type, name = 'match-element'): Html.Style => ({ viewTransitionName: name, viewTransitionClass: pattern }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { TransitionPattern };
