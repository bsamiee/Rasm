import { Appearance } from '@rasm/web-ui/appearance';
import { Choice } from '@rasm/web-ui/form/choice';
import { Array, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';

// --- [CONSTANTS] -----------------------------------------------------------------------

const APPEARANCES = { light: 'Light', dark: 'Dark', 'light dark': 'System' } as const satisfies Record<(typeof Appearance.Preference)['Type'], string>;

// --- [MODELS] --------------------------------------------------------------------------

const PreferenceChoice = Choice.of(Appearance.Preference);

const AppearanceMessage = UiSchema.TaggedEnum({ Changed: { preference: Appearance.Preference } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const AppearanceChoice = Html.component({
    name: 'AppearanceChoice',
    model: Schema.Null,
    message: AppearanceMessage,
    reads: { preference: Appearance.atom },
}).make({
    init: () => null,
    update: { Changed: ($, { preference }) => $.run(Appearance.atom.set(preference)) },
    view: (h) =>
        Appearance.Root(h, {
            props: { preference: h.reads.preference },
            slots: {
                content: PreferenceChoice(h, {
                    props: { label: 'Appearance', options: Array.map(Appearance.Preference.literals, (value) => ({ value, label: APPEARANCES[value] })), value: h.reads.preference },
                    onEmit: { Changed: ({ value }) => AppearanceMessage.Changed({ preference: value }) },
                }),
            },
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { AppearanceChoice };
