import { AppearancePreference } from '@rasm/web-ui/appearance/preference';
import { Choice } from '@rasm/web-ui/form/choice';
import { Array, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';

// --- [VALUES] --------------------------------------------------------------------------

const APPEARANCES = { light: 'Light', dark: 'Dark', 'light dark': 'System' } as const satisfies Record<(typeof AppearancePreference.Scheme)['Type'], string>;

// --- [TYPES] ---------------------------------------------------------------------------

const AppearanceMessage = UiSchema.TaggedEnum({ Changed: { scheme: AppearancePreference.Scheme } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const PreferenceChoice = Choice.of(AppearancePreference.Scheme);

const AppearanceChoice = Html.component({ name: 'AppearanceChoice', model: Schema.Null, message: AppearanceMessage, reads: { scheme: AppearancePreference.shared } }).make({
    init: () => null,
    update: { Changed: ($, { scheme }) => $.run(AppearancePreference.shared.set(() => scheme)) },
    view: (h) => PreferenceChoice(h, { props: { label: 'Appearance', options: Array.map(AppearancePreference.Scheme.literals, (value) => ({ value, label: APPEARANCES[value] })), value: h.reads.scheme }, onEmit: { Changed: ({ value }) => AppearanceMessage.Changed({ scheme: value }) } }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppearanceChoice };
