import { Effect, Schema, Stream } from 'effect';
import { Atom } from 'effect/reactivity';
import { Subscription } from 'effect/ui';
import { Html, HtmlHead } from 'effect/ui/html';
import { Preference } from '#/preference';

// --- [TYPES] ---------------------------------------------------------------------------

const Scheme = Schema.Literals(['light', 'dark', 'light dark']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const updateThemeColors = (scheme: typeof Scheme.Type) =>
    Effect.sync(() => {
        document.querySelectorAll<HTMLMetaElement>('meta[name="theme-color"]:is([media*="prefers-color-scheme"], [data-scheme])').forEach((meta) => {
            const colorScheme = meta.dataset['scheme'] ?? (meta.media.includes('dark') ? 'dark' : 'light');
            const media = { light: 'not all', dark: 'not all', [colorScheme]: 'all', 'light dark': `(prefers-color-scheme: ${colorScheme})` };
            Object.assign(meta.dataset, { scheme: colorScheme });
            meta.setAttribute('media', media[scheme]);
        });
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const preference = Preference.of('Appearance', { schema: Scheme, initial: 'light dark', sync: true });

const AppearancePreference = Object.assign(
    Html.component({ name: 'Appearance', model: Schema.Null, message: Schema.Never, reads: { scheme: preference }, slots: ['content'] }).make({
        init: () => null,
        update: ($) => $.model,
        subscriptions: () => [Subscription.make('AppearancePreference.Bar', Atom.toStream(preference.atom).pipe(Stream.tap(updateThemeColors), Stream.drain))],
        head: ({ reads }): readonly HtmlHead.Style[] => [HtmlHead.style(`@media screen { :root { color-scheme: ${reads.scheme}; } }`, { key: 'Appearance' })],
        view: (h) => h.slots.content,
    }),
    { Scheme, preference },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppearancePreference };
