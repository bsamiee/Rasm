import { AppearancePreference } from '@rasm/web-ui/appearance/preference';
import { InputChoice } from '@rasm/web-ui/input/choice';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';

// --- [VALUES] --------------------------------------------------------------------------

const APPEARANCES = { light: 'Light', dark: 'Dark', 'light dark': 'System' } as const satisfies Record<(typeof AppearancePreference.Scheme)['Type'], string>;

// --- [TYPES] ---------------------------------------------------------------------------

const AppearanceMessage = UiSchema.TaggedEnum({ Changed: { scheme: AppearancePreference.Scheme } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const AppearanceChoice = Html.component({ name: 'AppearanceChoice', model: Schema.Null, message: AppearanceMessage, reads: { scheme: AppearancePreference.preference, locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => null,
    update: { Changed: ($, { scheme }) => $.run(AppearancePreference.preference.set(() => scheme)) },
    view: (h) => InputChoice(h, { label: 'Appearance', presentation: 'segments', options: APPEARANCES, value: h.reads.scheme, onCommit: (scheme) => AppearanceMessage.Changed({ scheme }) }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppearanceChoice };
