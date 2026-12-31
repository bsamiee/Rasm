import { ShortcutRecording } from '@rasm/web-interaction/keyboard/recording';
import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { InputShortcut } from '@rasm/web-ui/input/shortcut';
import { Localized } from '@rasm/web-ui/localized';
import type { Hotkey } from '@tanstack/hotkeys';
import { Array, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Recorded: { keys: ShortcutRecording.Value }, Cleared: {}, Exported: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const KeyEditor = Html.component({ name: 'KeyEditor', props: Schema.Struct({ steps: Schema.Int, keys: Schema.NullOr(ShortcutRecording.Value) }), model: Schema.Struct({ keys: Schema.NullOr(ShortcutRecording.Value), log: Schema.Array(Schema.String) }), message: Message, reads: Localized.reads }).make({
    init: ({ props: { keys } }) => ({ keys, log: [] }),
    subscriptions: () => [Shortcuts({ export: { hotkey: 'Control+E', meta: { name: 'Export sheet' } } }, () => Message.Exported())],
    update: { Recorded: ($, { keys }) => $.set({ keys, log: [...$.model.log, Array.ensure(keys).join(' ')] }), Cleared: ($) => $.set({ keys: null, log: [...$.model.log, 'cleared'] }), Exported: ($) => $.evolve({ log: [...$.model.log, 'exported'] }) },
    view: (h, { keys, log }) =>
        h.main.children(
            InputShortcut(h, { label: 'Open the sheet list', value: keys, maxSteps: h.props.steps, platform: 'windows', reserved: ['Control+L'], assignments: { 'Print sheet': 'Control+P' }, onCommit: (recorded) => Message.Recorded({ keys: recorded }), onClear: Message.Cleared() }),
            h.output.attr('aria-label', 'Reports').children(log.join(', ')),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ShortcutCases = Case.make(KeyEditor, { empty: { props: { steps: 1, keys: null } }, held: { props: { steps: 1, keys: 'Control+K' satisfies Hotkey } }, sequence: { props: { steps: 2, keys: null } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShortcutCases };
