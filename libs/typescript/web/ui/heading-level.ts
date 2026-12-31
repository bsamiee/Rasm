import { Array, Number, Schema } from 'effect';
import { Html } from 'effect/ui/html';

// --- [VALUES] --------------------------------------------------------------------------

const tags = ['h1', 'h2', 'h3', 'h4', 'h5', 'h6'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const incrementLevel = (level = 1) => Number.min(level + 1, tags.length);

// --- [COMPOSITION] ---------------------------------------------------------------------

const HeadingLevel = Html.component({ name: 'HeadingLevel', model: Schema.Null, message: Schema.Never, reads: { parentLevel: { provider: 'self', optional: true } }, shares: { value: ({ reads }): number => incrementLevel(reads.parentLevel), schema: Schema.Int } }).make({
    init: () => null,
    update: ($) => $.model,
    parts: ({ reads }) => ({ heading: new Html.Element<never, never, Html.Events, HTMLHeadingElement, (typeof tags)[number]>(Array.getUnsafe(tags, incrementLevel(reads.parentLevel) - 1)) }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { HeadingLevel };
