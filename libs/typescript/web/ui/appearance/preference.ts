import { Schema } from 'effect';
import { Html, HtmlHead } from 'effect/ui/html';
import { Preference } from '#/preference';

// --- [TYPES] ---------------------------------------------------------------------------

const Scheme = Schema.Literals(['light', 'dark', 'light dark']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const shared = Preference.of('Appearance', { schema: Scheme, initial: 'light dark' });

const AppearancePreference = Object.assign(
    Html.component({ name: 'Appearance', model: Schema.Null, message: Schema.Never, reads: { scheme: shared }, slots: ['content'] }).make({
        init: () => null,
        update: ($) => $.model,
        head: ({ reads }): readonly HtmlHead.Style[] => [HtmlHead.style(`:root { color-scheme: ${reads.scheme}; }`, { key: 'Appearance' })],
        view: (h) => h.slots.content,
    }),
    { Scheme, shared },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppearancePreference };
