import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Messages } from '#/messages';

// --- [CONSTANTS] -----------------------------------------------------------------------

const undetermined = new Intl.Locale('und');

// --- [COMPOSITION] ---------------------------------------------------------------------

const SkipLink = Html.component({
    name: 'SkipLink',
    props: Schema.Struct({ target: Schema.String }),
    model: Schema.Null,
    message: Schema.Never,
    reads: { locale: { provider: Messages.Locale, optional: true } },
}).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.a.attrs({ href: `#${encodeURIComponent(h.props.target)}`, 'data-skip-link': '' }).children(Messages.builtin(h.reads.locale ?? undetermined).skip),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SkipLink };
