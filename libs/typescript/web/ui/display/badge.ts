import { Schema } from 'effect';
import { Html } from 'effect/ui/html';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Badge = Html.component({
    name: 'Badge',
    props: Schema.Struct({ label: Schema.String, tone: Schema.optional(Schema.Literals(['neutral', 'accent', 'success', 'warning', 'danger'])) }),
    model: Schema.Null,
    message: Schema.Never,
}).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.span.attr('data-badge', h.props.tone ?? 'neutral').children(h.props.label),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Badge };
