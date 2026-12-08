import { Schema } from 'effect';
import { Html } from 'effect/ui/html';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Skeleton = Html.component({
    name: 'Skeleton',
    props: Schema.Struct({ loading: Schema.Boolean }),
    model: Schema.Null,
    message: Schema.Never,
}).make({
    init: () => null,
    update: ($) => $.model,
    parts: (p) => ({ root: p.part((b) => b.attrs(p.props.loading ? { 'data-skeleton': '', 'aria-hidden': 'true', inert: '' } : {})) }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Skeleton };
