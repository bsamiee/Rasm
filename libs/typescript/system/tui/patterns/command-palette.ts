import { OpenTui, OpenTuiSubscription } from '@effect/ui-opentui';
import { Query } from '@rasm/search/query';
import { Array, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { type ShortcutHint, StatusBar } from '#/patterns/status-bar';
import { TuiTokens } from '#/theme/tokens';

// --- [TYPES] ---------------------------------------------------------------------------

type PaletteMessage = typeof PaletteMessage.Type;
type PaletteEvent = typeof PaletteEvent.Type;

interface PaletteTriggerOptions {
    readonly colon?: boolean | undefined;
}

interface PaletteOpenHandlers<Msg> {
    readonly close: Msg;
    readonly next: Msg;
    readonly previous: Msg;
    readonly confirm: Msg;
}

interface CommandPaletteViewOptions<Msg> {
    readonly open: boolean;
    readonly query: string;
    readonly cursor: number;
    readonly commands: readonly PaletteCommand[];
    readonly placeholder?: string | undefined;
    readonly title?: string | undefined;
    readonly maxVisible?: number | undefined;
    readonly tokens?: TuiTokens | undefined;
    readonly onQueryChange: (value: string) => Msg;
    readonly onConfirm: Msg;
    readonly onSelectItem?: ((id: string) => Msg) | undefined;
}

// --- [MODELS] --------------------------------------------------------------------------

class PaletteCommand extends Schema.Class<PaletteCommand, { readonly brand: unique symbol }>('PaletteCommand')({
    id: Schema.String,
    title: Schema.String,
    category: Schema.optionalKey(Schema.String),
    keywords: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    shortcut: Schema.optionalKey(Schema.String),
    disabled: Schema.optionalKey(Schema.Boolean),
}) {}

class PaletteState extends Schema.Class<PaletteState, { readonly brand: unique symbol }>('PaletteState')({
    open: Schema.Boolean,
    query: Schema.String,
    cursor: Schema.Int,
}) {
    static readonly initial = (open = false): PaletteState => PaletteState.make({ open, query: '', cursor: 0 });
}

const PaletteMessage = UiSchema.TaggedEnum({
    Opened: {},
    Closed: {},
    QueryChanged: { value: Schema.String },
    MovedNext: {},
    MovedPrevious: {},
    Confirmed: {},
    ClickedItem: { id: Schema.String },
});

const PaletteEvent = UiSchema.TaggedEnum({
    Executed: { id: Schema.String },
    Dismissed: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const rank = (query: string, commands: readonly PaletteCommand[]): readonly PaletteCommand[] => {
    const enabled = commands.filter((command) => command.disabled !== true);
    return Query.rank(query, enabled, (command) => [command.title, ...(command.category === undefined ? [] : [command.category]), ...(command.keywords ?? [])]);
};

const triggerShortcuts = <Msg>(onOpen: Msg, options: PaletteTriggerOptions = {}): readonly ShortcutHint<Msg>[] => [{ key: 'k', mod: true, message: onOpen, label: 'commands', whileTyping: true }, ...(options.colon === false ? [] : [{ key: ':', message: onOpen, label: 'commands', whileTyping: false }])];

const openShortcuts = <Msg>(handlers: PaletteOpenHandlers<Msg>): readonly ShortcutHint<Msg>[] => [
    { key: 'escape', message: handlers.close, label: 'close', whileTyping: true },
    { key: 'down', message: handlers.next, label: 'next', repeat: true, whileTyping: true },
    { key: 'up', message: handlers.previous, label: 'prev', repeat: true, whileTyping: true },
    { key: 'return', message: handlers.confirm, label: 'run', whileTyping: true },
];

const clampCursor = (cursor: number, length: number): number => (length <= 0 ? 0 : Math.max(0, Math.min(length - 1, cursor)));

const view = <Msg>(h: OpenTui.H<Msg>, options: CommandPaletteViewOptions<Msg>) => {
    if (!options.open) {
        return h.box.visible(false);
    }
    const tokens = options.tokens ?? TuiTokens.dark;
    const ranked = rank(options.query, options.commands);
    const visible = Array.take(ranked, options.maxVisible ?? 10);
    const active = clampCursor(options.cursor, visible.length);
    const overlayStyle = tokens.panelStyle({ focused: true, elevated: true });
    const hints = StatusBar.hintsFrom(
        openShortcuts({
            close: options.onConfirm,
            next: options.onConfirm,
            previous: options.onConfirm,
            confirm: options.onConfirm,
        }),
    );
    return h.box
        .style({
            ...overlayStyle,
            position: 'absolute',
            top: 2,
            left: '15%',
            width: '70%',
            zIndex: 100,
            flexDirection: 'column',
            paddingX: 1,
            paddingY: 1,
            gap: 1,
            ...(tokens.surface.overlay === undefined ? undefined : { backgroundColor: tokens.surface.overlay }),
        })
        .title(options.title ?? 'Command Palette')
        .children(
            h.input
                .value(options.query)
                .placeholder(options.placeholder ?? 'Type a command…')
                .focused(true)
                .on('input', ({ value }) => options.onQueryChange(value))
                .on('enter', options.onConfirm),
            h.scrollbox.style({ flexDirection: 'column', maxHeight: options.maxVisible ?? 10, scrollY: true }).children(
                Array.isReadonlyArrayEmpty(visible)
                    ? h.text.style(tokens.textStyle('muted')).children('No matching commands')
                    : visible.map((command, index) => {
                          const selected = index === active;
                          const rowStyle = selected ? tokens.selectedRowStyle(true) : { box: {}, text: tokens.textStyle('primary') };
                          const row = h.box
                              .key(command.id)
                              .style({
                                  ...rowStyle.box,
                                  flexDirection: 'row',
                                  justifyContent: 'space-between',
                                  width: '100%',
                                  paddingX: 1,
                              })
                              .children(
                                  h.box
                                      .style({ flexDirection: 'row', gap: 1 })
                                      .children(
                                          h.text.style(selected ? rowStyle.text : tokens.textStyle('muted')).children(selected ? tokens.chrome.selectionIndicator : ' '),
                                          command.category !== undefined && h.text.style(tokens.textStyle('accent')).children(`[${command.category}]`),
                                          h.text.style(rowStyle.text).children(command.title),
                                      ),
                                  command.shortcut !== undefined && h.text.style(tokens.textStyle('muted')).children(command.shortcut),
                              );
                          return options.onSelectItem === undefined ? row : row.on('mousedown', options.onSelectItem(command.id));
                      }),
            ),
            h.box.style({ flexDirection: 'row', gap: 2 }).children(
                hints.map((hint) =>
                    h.text
                        .key(`palette-hint-${hint.keys}`)
                        .style(tokens.textStyle('muted'))
                        .children(h.span.style(tokens.textStyle('primary', { bold: true })).children(hint.keys), ` ${hint.label}`),
                ),
            ),
        );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const CommandPaletteComponent = OpenTui.component({
    name: 'CommandPalette',
    props: Schema.Struct({
        commands: Schema.Array(PaletteCommand),
        open: Schema.optionalKey(Schema.Boolean),
        title: Schema.optionalKey(Schema.String),
        placeholder: Schema.optionalKey(Schema.String),
        maxVisible: Schema.optionalKey(Schema.Int),
        colonTrigger: Schema.optionalKey(Schema.Boolean),
        tokens: Schema.optionalKey(TuiTokens),
    }),
    model: PaletteState,
    message: PaletteMessage,
    events: PaletteEvent,
}).make({
    init: ($) => PaletteState.initial($.props.open === true),
    onPropsChange: (props, previous) => {
        if (props.open === previous.open || props.open === undefined) {
            return;
        }
        return props.open ? PaletteMessage.Opened() : PaletteMessage.Closed();
    },
    update: ($, message) => {
        const ranked = Array.take(rank($.model.query, $.props.commands), $.props.maxVisible ?? 10);
        return PaletteMessage.match(message, {
            Opened: () => PaletteState.initial(true),
            Closed: () => $.set(PaletteState.initial(false)).emit(PaletteEvent.Dismissed()),
            QueryChanged: ({ value }) => PaletteState.make({ open: $.model.open, query: value, cursor: 0 }),
            MovedNext: () => PaletteState.make({ open: $.model.open, query: $.model.query, cursor: ranked.length === 0 ? 0 : ($.model.cursor + 1) % ranked.length }),
            MovedPrevious: () => PaletteState.make({ open: $.model.open, query: $.model.query, cursor: ranked.length === 0 ? 0 : ($.model.cursor - 1 + ranked.length) % ranked.length }),
            Confirmed: () => {
                const chosen = ranked[clampCursor($.model.cursor, ranked.length)];
                return chosen === undefined ? $.model : $.set(PaletteState.initial(false)).emit(PaletteEvent.Executed({ id: chosen.id }));
            },
            ClickedItem: ({ id }) => $.set(PaletteState.initial(false)).emit(PaletteEvent.Executed({ id })),
        });
    },
    subscriptions: ({ model, props }) => [
        !model.open && OpenTuiSubscription.shortcuts(triggerShortcuts(PaletteMessage.Opened(), { colon: props.colonTrigger })),
        model.open &&
            OpenTuiSubscription.shortcuts(
                openShortcuts<PaletteMessage>({
                    close: PaletteMessage.Closed(),
                    next: PaletteMessage.MovedNext(),
                    previous: PaletteMessage.MovedPrevious(),
                    confirm: PaletteMessage.Confirmed(),
                }),
            ),
    ],
    view: (h, model) =>
        view(h, {
            open: model.open,
            query: model.query,
            cursor: model.cursor,
            commands: h.props.commands,
            title: h.props.title,
            placeholder: h.props.placeholder,
            maxVisible: h.props.maxVisible,
            tokens: h.props.tokens,
            onQueryChange: (value) => PaletteMessage.QueryChanged({ value }),
            onConfirm: PaletteMessage.Confirmed(),
            onSelectItem: (id) => PaletteMessage.ClickedItem({ id }),
        }),
});

const CommandPalette = {
    Command: PaletteCommand,
    State: PaletteState,
    Message: PaletteMessage,
    Event: PaletteEvent,
    Component: CommandPaletteComponent,
    rank,
    triggerShortcuts,
    openShortcuts,
    view,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { CommandPalette, PaletteCommand, PaletteEvent, PaletteMessage, PaletteState, type CommandPaletteViewOptions, type PaletteOpenHandlers, type PaletteTriggerOptions };
