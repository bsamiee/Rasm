import { Effect, Schema, Stream } from 'effect';
import { Atom } from 'effect/reactivity';
import { Subscription } from 'effect/ui';
import { Html, HtmlHead } from 'effect/ui/html';
import { Preference } from '#/preference';

// --- [TYPES] ---------------------------------------------------------------------------

const Scheme = Schema.Literals(['light', 'dark', 'light dark']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const paintBar = (scheme: typeof Scheme.Type) =>
    Effect.sync(() => {
        document.querySelectorAll<HTMLMetaElement>('meta[name="theme-color"]:is([media*="prefers-color-scheme"], [data-scheme])').forEach((bar) => {
            const side = bar.dataset['scheme'] ?? (bar.media.includes('dark') ? 'dark' : 'light');
            const media = { light: 'not all', dark: 'not all', [side]: 'all', 'light dark': `(prefers-color-scheme: ${side})` };
            Object.assign(bar.dataset, { scheme: side });
            bar.setAttribute('media', media[scheme]);
        });
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const shared = Preference.of('Appearance', { schema: Scheme, initial: 'light dark', sync: true });

const AppearancePreference = Object.assign(
    Html.component({ name: 'Appearance', model: Schema.Null, message: Schema.Never, reads: { scheme: shared }, slots: ['content'] }).make({
        init: () => null,
        update: ($) => $.model,
        subscriptions: () => [Subscription.make('AppearancePreference.Bar', Atom.toStream(shared.atom).pipe(Stream.tap(paintBar), Stream.drain))],
        head: ({ reads }): readonly HtmlHead.Style[] => [HtmlHead.style(`@media screen { :root { color-scheme: ${reads.scheme}; } }`, { key: 'Appearance' })],
        view: (h) => h.slots.content,
    }),
    { Scheme, shared },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppearancePreference };
