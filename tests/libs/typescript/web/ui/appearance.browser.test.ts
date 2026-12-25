import { expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { AppearancePreference } from '@rasm/web-ui/appearance/preference';
import { Effect, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { BrowserHost, Html } from 'effect/ui/html';
import baseCss from '@rasm/web-ui/styles/base.css?inline';

// --- [FIXTURES] ------------------------------------------------------------------------

const Page = Html.component({ name: 'Page', model: Schema.Null, message: Schema.Never }).make({ init: () => null, update: ($) => $.model, view: (h) => h.main(AppearancePreference(h, { slots: { content: h.p('Text') } })) });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'colors the bar of the browser by the scheme the reader chose, and by the system until then',
    Effect.fnUntraced(function* () {
        yield* Effect.addFinalizer(() => Effect.promise(() => cookieStore.delete('Appearance')));
        const bars = yield* Effect.forEach(['light', 'dark'], (side) => attachElement('meta', { name: 'theme-color', media: `(prefers-color-scheme: ${side})` }));
        const registry = AtomRegistry.make();
        yield* BrowserHost.mountEffect(Page, {}, yield* attachElement('main'), { head: false }).pipe(Effect.provideService(AtomRegistry.AtomRegistry, registry));
        const media = () => bars.map((bar) => bar.media);
        yield* Effect.promise(() => expect.poll(media).toStrictEqual(['(prefers-color-scheme: light)', '(prefers-color-scheme: dark)']));

        registry.set(AppearancePreference.preference.atom, () => 'dark');
        yield* Effect.promise(() => expect.poll(media).toStrictEqual(['not all', 'all']));
    }),
);

it.live(
    'prints a page in light colors for a reader who chose dark ones',
    Effect.fnUntraced(function* () {
        yield* Effect.addFinalizer(() => Effect.promise(() => cookieStore.delete('Appearance')));
        yield* attachElement('style', { textContent: baseCss });
        const registry = AtomRegistry.make();
        yield* BrowserHost.mountEffect(Page, {}, yield* attachElement('main')).pipe(Effect.provideService(AtomRegistry.AtomRegistry, registry));
        const scheme = () => getComputedStyle(document.documentElement).colorScheme;
        registry.set(AppearancePreference.preference.atom, () => 'dark');
        yield* Effect.promise(() => expect.poll(scheme).toBe('dark'));

        yield* emulateMedia({ media: 'print' });
        yield* Effect.promise(() => expect.poll(scheme).toBe('light'));
    }),
);
