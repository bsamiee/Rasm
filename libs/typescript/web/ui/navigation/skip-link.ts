import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Messages } from '#/messages';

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
    view: (h) => h.a.attrs({ href: `#${encodeURIComponent(h.props.target)}`, 'data-skip-link': '', 'data-visually-hidden': 'focusable' }).children(Messages.builtin(h.reads.locale).skip),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SkipLink };
