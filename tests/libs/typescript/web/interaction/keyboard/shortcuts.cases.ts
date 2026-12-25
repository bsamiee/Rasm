import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { defineAppHotkeys, formatForAria, formatForDisplay } from '@tanstack/hotkeys';
import { Record, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Ran: { command: Schema.String }, Toggled: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const keys = defineAppHotkeys({ search: { hotkey: 'Mod+K' }, layers: { hotkey: ['G', 'L'] }, note: { hotkey: 'N' }, help: { hotkey: '?' }, all: { hotkey: 'Mod+A' }, save: { hotkey: 'Mod+S' }, redo: { hotkey: { default: 'Mod+Y', mac: 'Mod+Shift+Z' } } });

const CommandKeys = Html.component({ name: 'CommandKeys', model: Schema.Struct({ log: Schema.Array(Schema.String), pressed: Schema.Int }), message: Message }).make({
    init: () => ({ log: [], pressed: 0 }),
    subscriptions: () => [Shortcuts(keys, (command) => Message.Ran({ command }))],
    update: { Ran: ($, { command }) => $.evolve({ log: [...$.model.log, command] }), Toggled: ($) => $.evolve({ pressed: (count) => count + 1 }) },
    view: (h, { log, pressed }) =>
        h.div.children(
            h.input.attr('aria-label', 'Title'),
            h.button.on('click', Message.Toggled()).children('Freeze'),
            h.dl.children(Record.toEntries(keys).map(([command, { defaultHotkey }]) => h.div.key(command).children(h.dt.children(command), h.dd.children(h.kbd.attr('aria-label', formatForAria(defaultHotkey) ?? command).children(formatForDisplay(defaultHotkey)))))),
            h.output.attr('aria-label', 'Reports').children(log.join(' ')),
            h.output.attr('aria-label', 'Presses').children(`${pressed}`),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ShortcutsCases = Case.make(CommandKeys, { page: {} } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShortcutsCases };
