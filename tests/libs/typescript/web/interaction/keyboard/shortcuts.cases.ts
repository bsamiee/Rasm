import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { formatForAria, formatForDisplay } from '@tanstack/hotkeys';
import { Record, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Dialog } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const keys = { search: { hotkey: 'Mod+K' }, layers: { hotkey: ['G', 'L'] }, note: { hotkey: 'N' }, help: { hotkey: '?' }, all: { hotkey: 'Mod+A' }, save: { hotkey: 'Mod+S' }, redo: { hotkey: { default: 'Mod+Y', mac: 'Mod+Shift+Z' } }, settings: { hotkey: 'Mod+E' } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const CanvasMessage = UiSchema.TaggedEnum({ Turned: { id: Schema.String, isHeld: Schema.Boolean } });
const Message = UiSchema.TaggedEnum({ Ran: { command: Schema.String }, Toggled: {}, Shown: { open: Schema.Boolean } });

// --- [FIXTURES] ------------------------------------------------------------------------

const CommandKeys = Html.component({ name: 'CommandKeys', model: Schema.Struct({ log: Schema.Array(Schema.String), pressed: Schema.Int, open: Schema.Boolean }), message: Message }).make({
    init: () => ({ log: [], pressed: 0, open: false }),
    subscriptions: () => [Shortcuts(keys, (command) => Message.Ran({ command }))],
    update: { Ran: ($, { command }) => $.evolve({ log: [...$.model.log, command], open: command === 'settings' }), Toggled: ($) => $.evolve({ pressed: (count) => count + 1 }), Shown: ($, { open }) => $.evolve({ open }) },
    view: (h, { log, pressed, open }) =>
        h.div.children(
            h.input.attr('aria-label', 'Title'),
            h.button.on('click', Message.Toggled()).children('Freeze'),
            Dialog(h, {
                props: { open },
                onEmit: { RequestedOpen: () => Message.Shown({ open: true }), RequestedClose: () => Message.Shown({ open: false }), Settled: () => undefined },
                view: (dialog) => h.div.children(dialog.trigger(h.button).children('Sheet settings'), dialog.portal(h.div)?.children(dialog.viewport(h.div).children(dialog.popup(h.div).children(dialog.title(h.h2).children('Sheet settings'), dialog.close(h.button).children('Close'))))),
            }),
            h.dl.children(Record.toEntries(keys).map(([command, { hotkey }]) => h.div.key(command).children(h.dt.children(command), h.dd.children(h.kbd.attr('aria-label', formatForAria(hotkey) ?? command).children(formatForDisplay(hotkey)))))),
            h.output.attr('aria-label', 'Reports').children(log.join(' ')),
            h.output.attr('aria-label', 'Presses').children(`${pressed}`),
        ),
});

const PlanCanvas = Html.component({ name: 'PlanCanvas', model: Schema.Array(Schema.String), message: CanvasMessage }).make({
    init: () => [],
    subscriptions: () => [Shortcuts.hold({ pan: { hotkey: 'Space' }, measure: { hotkey: 'Alt' } }, CanvasMessage.Turned)],
    update: { Turned: ($, { id, isHeld }) => [...$.model, `${isHeld ? 'takes' : 'leaves'} ${id}`] },
    view: (h, log) => h.div.style({ minBlockSize: '1600px' }).children(h.input.attr('aria-label', 'Title'), h.output.attr('aria-label', 'Reports').children(log.join(', '))),
});

const RebindingPage = Html.component({ name: 'RebindingPage', model: Schema.Struct({ runs: Schema.Int, hasHelp: Schema.Boolean }), message: UiSchema.TaggedEnum({ Ran: {}, Rebound: {} }) }).make({
    init: () => ({ runs: 0, hasHelp: false }),
    subscriptions: ({ model: { hasHelp } }) => [Shortcuts({ note: { hotkey: 'N' }, ...(hasHelp && { help: { hotkey: '?' } }) }, () => ({ _tag: 'Ran' as const }))],
    update: { Ran: ($) => $.evolve({ runs: (count) => count + 1 }), Rebound: ($) => $.evolve({ hasHelp: (value) => !value }) },
    view: (h, { runs }) => h.div.children(h.button.on('click', { _tag: 'Rebound' as const }).children('Rebind'), h.output.attr('aria-label', 'Runs').children(`${runs}`)),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ShortcutsCases = { ...Case.make(CommandKeys, { page: {} } as const), ...Case.make(PlanCanvas, { canvas: {} } as const), ...Case.make(RebindingPage, { rebinding: {} } as const) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { ShortcutsCases };
