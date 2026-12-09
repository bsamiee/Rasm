import { Effect, Option, Schema } from 'effect';
import { Mount } from 'effect/ui';

// --- [MODELS] --------------------------------------------------------------------------

const Length = Schema.TemplateLiteralParser([Schema.Finite, 'px']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const CssLength = {
    Length,
    sideOffset: Mount.make('SideOffset', {}, (node: Element) => Effect.sync(() => Option.map(Schema.decodeUnknownOption(Length)(getComputedStyle(node).getPropertyValue('--space-3xs')), ([length]) => length))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { CssLength };
