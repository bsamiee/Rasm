import { KeyScope } from '@rasm/web-interaction/keyboard/scope';
import { ActionButton } from '@rasm/web-ui/actions/button';
import { CommandPalette } from '@rasm/web-ui/commands/palette';
import { CommandRegistry } from '@rasm/web-ui/commands/registry';
import { Array, Effect, Record, Schema } from 'effect';
import { AsyncResult, AtomRegistry } from 'effect/reactivity';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Dialog } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Ran: { action: Schema.String }, Toggled: {}, Searched: { query: Schema.String }, ToggledDialog: { open: Schema.Boolean }, Opened: { open: Schema.Boolean }, ToggledOffer: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const toLogMessage = (action: string) => Message.Ran({ action });

const RoomAreaForm = CommandRegistry.makeForm(Schema.Struct({ name: Schema.NonEmptyString, area: Schema.Finite.check(Schema.isGreaterThan(0, { message: 'Enter an area above zero' })) }), ({ name, area }) => toLogMessage(`add ${name} of ${area}`));

const RoomNameForm = CommandRegistry.makeForm(Schema.Struct({ name: Schema.NonEmptyString.check(Schema.isPattern(/^\D/v, { message: 'Start with a letter' })) }), ({ name }) => toLogMessage(`create ${name}`));

const DraftNameForm = CommandRegistry.makeForm(Schema.Struct({ name: Schema.NonEmptyString }), ({ name }) => toLogMessage(`publish ${name}`));

const joineryStandard = { id: 'din', label: 'DIN 919 joinery', message: toLogMessage('standard din') };

const buildRoom = (id: string, label: string) => ({
    id,
    label,
    group: 'Room',
    keywords: ['space'],
    defaultAction: 'open',
    actions: [
        { id: 'open', label: 'Open room', message: toLogMessage(`open ${id}`) },
        { id: 'rename', label: 'Rename room', shortcut: 'Mod+E' as const, message: toLogMessage(`rename ${id}`) },
        { id: 'remove', label: 'Remove room', tone: 'danger' as const, shortcut: 'Mod+Backspace' as const, message: toLogMessage(`remove ${id}`) },
    ],
});

const rooms = ['Entrance hall', 'Reading room', 'Courtyard', 'Archive', 'Workshop', 'Plant room'].map((title, index) => ({ ...buildRoom(title.toLowerCase().replace(' ', '-'), title), ...(index === 0 && { shortcut: 'Mod+Shift+H' as const }) }));

const manyRooms = Array.makeBy(10_000, (index) => buildRoom(`${index}`, `Room ${index}`));

const exportDrawing = { id: 'export', label: 'Export drawing', group: { label: 'Files', choice: 'one' }, shortcut: { default: 'Mod+Shift+E', mac: 'Mod+Shift+X' }, effect: Effect.succeed('Exported as a PDF') } as const;

const clearDrawing = { id: 'clear', label: 'Clear drawing', hold: { for: '1 second', instead: toLogMessage('ask before clearing') }, message: toLogMessage('clear') } as const;

const shareMenu = { id: 'share', label: 'Share drawing', message: toLogMessage('share'), actions: [{ id: 'link', label: 'Copy a link', message: toLogMessage('copy') }, null, { id: 'send', label: 'Send to…', actions: [{ id: 'joiner', label: 'Joiner', message: toLogMessage('send to the joiner') }] }] };

const Drawing = Html.component({
    name: 'Drawing',
    props: Schema.Struct(Schema.optionalKey(Schema.Boolean).pipe((flag) => ({ busy: flag, loading: flag, failed: flag, many: flag, preview: flag, inline: flag, files: flag }))),
    model: Schema.Struct({ log: Schema.Array(Schema.String), grid: Schema.Boolean, query: Schema.String, dialog: Schema.Boolean, open: Schema.Boolean, isOfferRemoved: Schema.Boolean }),
    message: Message,
}).make({
    init: () => ({ log: [], grid: true, query: '', dialog: false, open: false, isOfferRemoved: false }),
    update: {
        Ran: ($, { action }) => $.evolve({ log: [...$.model.log, action] }),
        Toggled: ($) => $.evolve({ grid: !$.model.grid }),
        Searched: ($, { query }) => $.evolve({ query }),
        ToggledDialog: ($, { open }) => $.evolve({ dialog: open }),
        Opened: ($, { open }) => $.evolve({ open }),
        ToggledOffer: ($) => $.evolve({ isOfferRemoved: !$.model.isOfferRemoved }),
    },
    view: (h, { log, grid, query, dialog, open, isOfferRemoved }) => {
        const { busy = false, loading = false, failed = false, many = false, preview = false, inline = false, files = false } = h.props;
        const sheet = [
            { id: 'save', label: 'Save drawing', group: 'Drawing', shortcut: 'Mod+S' as const, keywords: ['store'], message: toLogMessage('save') },
            {
                id: 'publish',
                label: 'Publish set',
                group: 'Drawing',
                keywords: ['release', 'issue'],
                shortcut: 'Mod+Shift+P' as const,
                disabled: busy ? 'Wait for the upload' : false,
                result: AsyncResult.initial(loading),
                message: toLogMessage('publish'),
                actions: [{ id: 'draft', label: 'Publish as a draft', form: DraftNameForm }],
            },
            { id: 'grid', label: 'Show grid', group: 'View', shortcut: 'G' as const, checked: grid, message: Message.Toggled() },
            {
                id: 'scale',
                label: 'Change scale…',
                group: 'View',
                shortcut: 'Mod+Shift+L' as const,
                actions: [
                    { id: 'half', label: '1:50', message: toLogMessage('1:50') },
                    { id: 'full', label: '1:100', message: toLogMessage('1:100') },
                ],
            },
            { id: 'nudge', label: 'Nudge right', group: 'View', shortcut: 'ArrowRight' as const, repeats: true, message: toLogMessage('nudge') },
            { id: 'rooms', label: 'Find room…', group: 'Go to', actions: many ? manyRooms : rooms },
            { id: 'standards', label: 'Search standards…', group: 'Go to', result: failed ? AsyncResult.fail('offline') : AsyncResult.initial(loading), onQuery: (text: string) => Message.Searched({ query: text }), actions: query !== '' && joineryStandard.label.includes(query) ? [joineryStandard] : [] },
            { id: 'help', label: 'Read the handbook', group: 'Go to', href: '#handbook' },
            { id: 'create', label: 'Create room', form: RoomNameForm },
            { id: 'add', label: 'Add room by area', shortcut: 'Mod+Shift+A' as const, form: RoomAreaForm },
        ];
        const sharedActions = files ? [exportDrawing, clearDrawing, shareMenu] : [];
        return CommandRegistry(h, {
            view: () =>
                h.div.children(
                    h.main.children(
                        isOfferRemoved ? undefined : CommandRegistry.offer(h, [...sheet, ...sharedActions]),
                        files ? ActionButton(h, exportDrawing) : undefined,
                        h.input.attr('aria-label', 'Sheet title'),
                        h.button.on('click', Message.Opened({ open: true })).children('Commands'),
                        h.button.on('click', Message.ToggledDialog({ open: true })).children('Settings'),
                        h.button.on('click', Message.ToggledOffer()).children('Leave'),
                    ),
                    ...['Left', 'Right'].map((side) =>
                        h.section
                            .key(side)
                            .attr('aria-label', side)
                            .onMount(KeyScope({ scope: side }))
                            .children(CommandRegistry.offer(h, [{ id: 'split', label: 'Split pane', group: side, shortcut: 'Mod+D', message: toLogMessage(`split ${side}`) }], { key: side }), h.button.children(`${side} pane`)),
                    ),
                    Dialog(h, {
                        props: { open: dialog },
                        onEmit: { RequestedClose: () => Message.ToggledDialog({ open: false }), RequestedOpen: () => undefined, Settled: () => undefined },
                        view: (parts) =>
                            h.div.children(
                                parts
                                    .portal(h.div)
                                    ?.children(
                                        parts
                                            .popup(h.div)
                                            .children(
                                                h.div
                                                    .onMount(KeyScope({ scope: 'settings', active: true, exclusive: true }))
                                                    .children(CommandRegistry.offer(h, [{ id: 'reset', label: 'Reset settings', shortcut: 'Mod+S', message: toLogMessage('reset') }], { key: 'settings' }), parts.title(h.h2).children('Settings'), parts.close(h.button).children('Done')),
                                            ),
                                    ),
                            ),
                    }),
                    h.output.attr('aria-label', 'Log').children(log.join(', ')),
                    CommandPalette(h, { shortcut: 'Mod+K', placement: inline ? 'inline' : 'dialog', ...(!inline && { open: open ? true : undefined, onOpen: (nextOpen) => Message.Opened({ open: nextOpen }) }), ...(preview && { preview: ({ label }) => h.p.children(`About ${label}`) }) }),
                ),
        });
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const PaletteCases = Case.make(
    Drawing,
    Record.map({ page: {}, busy: { busy: true }, loading: { loading: true }, failed: { failed: true }, many: { many: true }, preview: { preview: true }, inline: { inline: true }, files: { files: true } }, (props) => ({ props, layer: AtomRegistry.layer })),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { PaletteCases };
