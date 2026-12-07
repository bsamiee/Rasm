import { OpenTui, OpenTuiSubscription } from '@effect/ui-opentui';
import { Query } from '@rasm/search/query';
import { Array, Match, Number, Option, Predicate, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { AppShell } from '#/patterns/shell';
import { TuiTokens } from '#/theme/tokens';

// --- [MODELS] --------------------------------------------------------------------------

class Command extends Schema.Opaque<Command>()(Schema.Struct({ id: Schema.String, title: Schema.String, category: Schema.optionalKey(Schema.String), keywords: Schema.String.pipe(Schema.Array, Schema.optionalKey), shortcut: Schema.optionalKey(Schema.String), disabled: Schema.optionalKey(Schema.Boolean) })) {}

const State = Schema.Struct({ open: Schema.Boolean, query: Schema.String, cursor: Schema.Int });
const Message = UiSchema.TaggedEnum({ Opened: {}, Closed: {}, QueryChanged: { value: Schema.String }, Moved: { offset: Schema.Int }, Confirmed: {}, ClickedItem: { id: Schema.String } });
const Event = UiSchema.TaggedEnum({ Executed: { id: Schema.String }, Dismissed: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const rank = (query: string, commands: readonly Command[]): readonly Command[] =>
    Query.default
        .index(
            commands.filter((command) => command.disabled !== true),
            (command) => [command.title, command.category, ...(command.keywords ?? [])].filter(Predicate.isNotUndefined),
        )
        .rank(query);

const triggerShortcuts = <Msg>(onOpen: Msg, { colon = true }: { readonly colon?: boolean | undefined } = {}) => [{ key: 'k', mod: true, message: onOpen, label: 'commands', whileTyping: true }, ...(colon ? [{ key: ':', message: onOpen, label: 'commands', whileTyping: false }] : [])];

const openShortcuts = <Msg>(messages: { readonly close: Msg; readonly next: Msg; readonly previous: Msg; readonly confirm: Msg }) => [
    { key: 'escape', message: messages.close, label: 'close', whileTyping: true },
    { key: 'down', message: messages.next, label: 'next', repeat: true, whileTyping: true },
    { key: 'up', message: messages.previous, label: 'prev', repeat: true, whileTyping: true },
    { key: 'return', message: messages.confirm, label: 'run', whileTyping: true },
];

const render = <Msg>(
    h: OpenTui.H<Msg>,
    options: Omit<(typeof State)['Type'], 'open'> & {
        readonly commands: readonly Command[];
        readonly placeholder?: string | undefined;
        readonly title?: string | undefined;
        readonly maxVisible?: number | undefined;
        readonly tokens?: TuiTokens | undefined;
        readonly onQueryChange: (value: string) => Msg;
        readonly onConfirm: Msg;
        readonly onSelectItem?: ((id: string) => Msg) | undefined;
    },
) => {
    const tokens = options.tokens ?? TuiTokens.dark;
    const maxVisible = options.maxVisible ?? 10;
    const visible = Array.take(rank(options.query, options.commands), maxVisible);
    const active = Number.clamp(options.cursor, { minimum: 0, maximum: Math.max(0, visible.length - 1) });
    return h.box
        .style({ ...tokens.panelStyle({ focused: true, surface: 'overlay' }), position: 'absolute', top: 2, left: '15%', width: '70%', zIndex: 100, flexDirection: 'column', paddingX: 1, paddingY: 1, gap: 1 })
        .title(options.title ?? 'Command Palette')
        .children(
            h.input
                .style(tokens.inputStyle())
                .value(options.query)
                .placeholder(options.placeholder ?? 'Type a command…')
                .focused(true)
                .on('input', ({ value }) => options.onQueryChange(value))
                .on('enter', options.onConfirm),
            h.scrollbox.style({ flexDirection: 'column', maxHeight: maxVisible, scrollY: true }).children(
                Array.isReadonlyArrayEmpty(visible)
                    ? h.text.style(tokens.textStyle('muted')).children('No matching commands')
                    : visible.map((command, index) => {
                          const row = tokens.rowStyle({ selected: index === active, focused: true });
                          const box = h.box
                              .key(command.id)
                              .style({ ...row.box, flexDirection: 'row', justifyContent: 'space-between', width: '100%', paddingX: 1 })
                              .children(
                                  h.box.style({ flexDirection: 'row', gap: 1 }).children(h.text.style(row.text).children(row.marker), command.category !== undefined && h.text.style(tokens.textStyle('accent')).children(`[${command.category}]`), h.text.style(row.text).children(command.title)),
                                  command.shortcut !== undefined && h.text.style(tokens.textStyle('muted')).children(command.shortcut),
                              );
                          return options.onSelectItem === undefined ? box : box.on('mousedown', options.onSelectItem(command.id));
                      }),
            ),
            AppShell.hintBar(h, AppShell.hintsFrom(openShortcuts({ close: 0, next: 0, previous: 0, confirm: 0 })), tokens),
        );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const initial = (open: boolean) => ({ open, query: '', cursor: 0 });

const component = OpenTui.component({
    name: 'CommandPalette',
    props: Schema.Struct({
        commands: Schema.Array(Command),
        open: Schema.optionalKey(State.fields.open),
        title: Schema.optionalKey(Schema.String),
        placeholder: Schema.optionalKey(Schema.String),
        maxVisible: Schema.optionalKey(Schema.Int),
        colonTrigger: Schema.optionalKey(Schema.Boolean),
        tokens: Schema.optionalKey(TuiTokens),
    }),
    model: State,
    message: Message,
    events: Event,
}).make({
    init: ($) => initial($.props.open === true),
    onPropsChange: ({ open }, previous) =>
        Match.value({ open, changed: open !== previous.open }).pipe(
            Match.when({ open: true, changed: true }, () => Message.Opened()),
            Match.when({ open: false, changed: true }, () => Message.Closed()),
            Match.orElse(() => undefined),
        ),
    update: ($, message) => {
        const ranked = Array.take(rank($.model.query, $.props.commands), $.props.maxVisible ?? 10);
        return Message.match(message, {
            Opened: () => initial(true),
            Closed: () => $.set(initial(false)).emit(Event.Dismissed()),
            QueryChanged: ({ value }) => $.evolve({ query: value, cursor: 0 }),
            Moved: ({ offset }) => $.evolve({ cursor: Number.clamp(($.model.cursor + offset + ranked.length) % ranked.length, { minimum: 0, maximum: Math.max(0, ranked.length - 1) }) }),
            Confirmed: () =>
                Option.match(Array.get(ranked, Number.clamp($.model.cursor, { minimum: 0, maximum: Math.max(0, ranked.length - 1) })), {
                    onNone: () => $.model,
                    onSome: ({ id }) => $.set(initial(false)).emit(Event.Executed({ id })),
                }),
            ClickedItem: ({ id }) => $.set(initial(false)).emit(Event.Executed({ id })),
        });
    },
    subscriptions: ({ model, props }) => [
        !model.open && OpenTuiSubscription.shortcuts(triggerShortcuts(Message.Opened(), { colon: props.colonTrigger })),
        model.open && OpenTuiSubscription.shortcuts(openShortcuts<(typeof Message)['Type']>({ close: Message.Closed(), next: Message.Moved({ offset: 1 }), previous: Message.Moved({ offset: -1 }), confirm: Message.Confirmed() })),
    ],
    view: (h, model) => (model.open ? render(h, { ...h.props, ...model, onQueryChange: (value) => Message.QueryChanged({ value }), onConfirm: Message.Confirmed(), onSelectItem: (id) => Message.ClickedItem({ id }) }) : h.box.visible(false)),
});

const CommandPalette = Object.assign(component, { Command, State, Message, Event, rank, triggerShortcuts, openShortcuts, render });

// --- [EXPORTS] -------------------------------------------------------------------------

export { CommandPalette };
