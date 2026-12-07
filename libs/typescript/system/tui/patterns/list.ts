import { OpenTui, OpenTuiCommand, OpenTuiSubscription } from '@effect/ui-opentui';
import type { ScrollBoxRenderable } from '@opentui/core';
import { Array, Cause, Option, Schema } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Component, type Renderer, UiSchema } from 'effect/ui';
import type { ShortcutHint } from '#/patterns/status-bar';
import { TuiTokens } from '#/theme/tokens';

// --- [TYPES] ---------------------------------------------------------------------------

type ListAction = typeof ListAction.Type;
type ListComponentMessage = typeof ListComponentMessage.Type;
type ListComponentEvent = typeof ListComponentEvent.Type;

interface ListItemRenderState {
    readonly index: number;
    readonly selected: boolean;
    readonly focused: boolean;
}

interface ListShortcutOptions {
    readonly vim?: boolean | undefined;
    readonly whileTyping?: boolean | undefined;
}

interface SelectableListViewOptions<Msg, Item, E, R = never> {
    readonly items: AsyncResult.AsyncResult<readonly Item[], E>;
    readonly cursor: number;
    readonly focused?: boolean | undefined;
    readonly tokens?: TuiTokens | undefined;
    readonly scrollRef?: Renderer.Ref<ScrollBoxRenderable> | undefined;
    readonly title?: string | undefined;
    readonly height?: number | 'auto' | `${number}%` | undefined;
    readonly loadingText?: string | undefined;
    readonly emptyText?: string | undefined;
    readonly refreshingText?: string | undefined;
    readonly keepPreviousOnFailure?: boolean | undefined;
    readonly keyOf: (item: Item, index: number) => string;
    readonly renderItem: (item: Item, state: ListItemRenderState) => OpenTui.NoTextInput<Msg, R>;
    readonly renderError?: ((failure: AsyncResult.Failure<readonly Item[], E>) => string) | undefined;
    readonly onSelect?: ((index: number) => Msg) | undefined;
}

// --- [MODELS] --------------------------------------------------------------------------

const ListAction = UiSchema.TaggedEnum({
    MoveNext: {},
    MovePrevious: {},
    PageDown: {},
    PageUp: {},
    MoveFirst: {},
    MoveLast: {},
    Activate: {},
    JumpTo: { index: Schema.Int },
});

class ListItem extends Schema.Class<ListItem, { readonly brand: unique symbol }>('ListItem')({
    id: Schema.String,
    label: Schema.String,
    description: Schema.optionalKey(Schema.String),
    disabled: Schema.optionalKey(Schema.Boolean),
}) {}

class ListState extends Schema.Class<ListState, { readonly brand: unique symbol }>('ListState')({
    cursor: Schema.Int,
    scrollOffset: Schema.Int,
    pageSize: Schema.Int,
}) {
    static readonly initial = (pageSize = 10): ListState => ListState.make({ cursor: 0, scrollOffset: 0, pageSize: Math.max(1, pageSize) });

    apply(length: number, action: ListAction, wrap = false): ListState {
        if (length <= 0) {
            return ListState.make({ cursor: 0, scrollOffset: 0, pageSize: this.pageSize });
        }
        const maxIndex = length - 1;
        const clampedCurrent = clampIndex(this.cursor, maxIndex);
        const pageStep = Math.max(1, this.pageSize);
        const nextCursor = ListAction.match(action, {
            MoveNext: () => {
                if (clampedCurrent < maxIndex) {
                    return clampedCurrent + 1;
                }
                return wrap ? 0 : maxIndex;
            },
            MovePrevious: () => {
                if (clampedCurrent > 0) {
                    return clampedCurrent - 1;
                }
                return wrap ? maxIndex : 0;
            },
            PageDown: () => Math.min(maxIndex, clampedCurrent + pageStep),
            PageUp: () => Math.max(0, clampedCurrent - pageStep),
            MoveFirst: () => 0,
            MoveLast: () => maxIndex,
            Activate: () => clampedCurrent,
            JumpTo: ({ index }) => clampIndex(index, maxIndex),
        });
        const maxOffset = Math.max(0, length - pageStep);
        const boundedOffset = Math.min(this.scrollOffset, maxOffset);
        const nextOffset = nextCursor < boundedOffset ? nextCursor : Math.max(boundedOffset, nextCursor - pageStep + 1);
        return ListState.make({ cursor: nextCursor, scrollOffset: nextOffset, pageSize: this.pageSize });
    }
}

const ListComponentMessage = UiSchema.TaggedEnum({
    Navigated: { action: ListAction },
});

const ListComponentEvent = UiSchema.TaggedEnum({
    SelectionChanged: { index: Schema.Int, item: ListItem },
    Activated: { index: Schema.Int, item: ListItem },
});

const ListItemsResult = AsyncResult.Schema({
    success: Schema.Array(ListItem),
    error: Schema.String,
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const clampIndex = (index: number, maxIndex: number): number => Math.max(0, Math.min(maxIndex, index));

const shortcuts = <Msg>(map: (action: ListAction) => Msg, options: ListShortcutOptions = {}): readonly ShortcutHint<Msg>[] => {
    const vim = options.vim ?? true;
    const whileTyping = options.whileTyping ?? false;
    return [
        { key: 'down', message: map(ListAction.MoveNext()), label: 'next', repeat: true, whileTyping },
        ...(vim ? [{ key: 'j', message: map(ListAction.MoveNext()), label: 'next', repeat: true, whileTyping }] : []),
        { key: 'up', message: map(ListAction.MovePrevious()), label: 'prev', repeat: true, whileTyping },
        ...(vim ? [{ key: 'k', message: map(ListAction.MovePrevious()), label: 'prev', repeat: true, whileTyping }] : []),
        { key: 'pagedown', message: map(ListAction.PageDown()), label: 'page', repeat: true, whileTyping },
        { key: 'pageup', message: map(ListAction.PageUp()), label: 'page', repeat: true, whileTyping },
        { key: 'home', message: map(ListAction.MoveFirst()), label: 'top', whileTyping },
        ...(vim ? [{ key: 'g', message: map(ListAction.MoveFirst()), label: 'top', whileTyping }] : []),
        { key: 'end', message: map(ListAction.MoveLast()), label: 'bottom', whileTyping },
        ...(vim ? [{ key: 'g', shift: true, message: map(ListAction.MoveLast()), label: 'bottom', whileTyping }] : []),
        { key: 'return', message: map(ListAction.Activate()), label: 'open', whileTyping },
    ];
};

const scrollCommand = <Msg>(ref: Renderer.Ref<ScrollBoxRenderable>, state: ListState, onScrolled: (result: OpenTuiCommand.Found) => Msg) => OpenTuiCommand.scrollTo(ref, state.scrollOffset, onScrolled);

const renderRows = <Msg, Item, E, R>(h: OpenTui.H<Msg>, items: readonly Item[], waiting: boolean, options: SelectableListViewOptions<Msg, Item, E, R>, tokens: TuiTokens, focused: boolean) => {
    const clampedCursor = Array.isReadonlyArrayEmpty(items) ? 0 : clampIndex(options.cursor, items.length - 1);
    const panelStyle = tokens.panelStyle({ focused });
    const title = waiting && options.title !== undefined ? `${options.title} (${options.refreshingText ?? 'refreshing'})` : options.title;
    const baseBox = h.scrollbox
        .style({
            ...panelStyle,
            flexGrow: 1,
            flexDirection: 'column',
            scrollY: true,
            ...(options.height === undefined ? undefined : { height: options.height }),
        })
        .focused(focused)
        .title(title);
    const scrollbox = options.scrollRef === undefined ? baseBox : baseBox.ref(options.scrollRef);
    return Array.isReadonlyArrayEmpty(items)
        ? scrollbox.children(h.box.style({ padding: 1 }).children(h.text.style(tokens.textStyle('muted')).children(options.emptyText ?? 'No items')))
        : scrollbox.children(
              items.map((item, index) => {
                  const selected = index === clampedCursor;
                  const rowStyle = selected ? tokens.selectedRowStyle(focused) : { box: {}, text: tokens.textStyle('primary') };
                  const row = h.box
                      .key(options.keyOf(item, index))
                      .style({
                          ...rowStyle.box,
                          flexDirection: 'row',
                          width: '100%',
                          paddingX: 1,
                          gap: 1,
                      })
                      .children(h.text.style(selected ? rowStyle.text : tokens.textStyle('muted')).children(selected ? tokens.chrome.selectionIndicator : ' '), options.renderItem(item, { index, selected, focused }));
                  return options.onSelect === undefined ? row : row.on('mousedown', options.onSelect(index));
              }),
          );
};

const view = <Msg, Item, E, R = never>(h: OpenTui.H<Msg>, options: SelectableListViewOptions<Msg, Item, E, R>) => {
    const tokens = options.tokens ?? TuiTokens.dark;
    const focused = options.focused ?? true;
    return AsyncResult.match(options.items, {
        onInitial: () =>
            h.box
                .style({ ...tokens.panelStyle({ focused }), flexGrow: 1, padding: 1, ...(options.height === undefined ? undefined : { height: options.height }) })
                .title(options.title)
                .children(h.text.style(tokens.textStyle('muted')).children(options.loadingText ?? 'Loading…')),
        onFailure: (failure) => {
            const errorText = options.renderError === undefined ? Cause.pretty(failure.cause) : options.renderError(failure);
            const previous = options.keepPreviousOnFailure === false ? Option.none() : failure.previousSuccess;
            return Option.match(previous, {
                onNone: () =>
                    h.box
                        .style({
                            ...tokens.panelStyle({ focused }),
                            flexGrow: 1,
                            padding: 1,
                            ...(tokens.border.danger === undefined ? undefined : { borderColor: tokens.border.danger }),
                            ...(options.height === undefined ? undefined : { height: options.height }),
                        })
                        .title(options.title)
                        .children(h.text.style(tokens.textStyle('danger', { bold: true })).children(errorText)),
                onSome: (stale) =>
                    h.box
                        .style({ flexGrow: 1, flexDirection: 'column', ...(options.height === undefined ? undefined : { height: options.height }) })
                        .children(h.box.style({ paddingX: 1 }).children(h.text.style(tokens.textStyle('danger', { bold: true })).children(errorText)), renderRows(h, stale.value, failure.waiting, options, tokens, focused)),
            });
        },
        onSuccess: (success) => renderRows(h, success.value, success.waiting, options, tokens, focused),
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const listScrollRef = OpenTui.ref('selectable-list-scrollbox', 'scrollbox');

const SelectableListComponent = OpenTui.component({
    name: 'SelectableList',
    props: Schema.Struct({
        items: ListItemsResult,
        title: Schema.optionalKey(Schema.String),
        focused: Schema.optionalKey(Schema.Boolean),
        pageSize: Schema.optionalKey(Schema.Int),
        wrap: Schema.optionalKey(Schema.Boolean),
        vim: Schema.optionalKey(Schema.Boolean),
        loadingText: Schema.optionalKey(Schema.String),
        emptyText: Schema.optionalKey(Schema.String),
        tokens: Schema.optionalKey(TuiTokens),
    }),
    model: ListState,
    message: ListComponentMessage,
    events: ListComponentEvent,
}).make({
    init: ($) => ListState.initial($.props.pageSize),
    update: ($, message) => {
        const items = $.props.items.pipe(AsyncResult.value, Option.getOrElse(Array.empty<ListItem>));
        const next = $.model.apply(items.length, message.action, $.props.wrap === true);
        const selected = items[next.cursor];
        const scrolled = next.scrollOffset === $.model.scrollOffset ? $.set(next) : $.set(next).run(scrollCommand(listScrollRef, next, () => Component.noop));
        if (selected === undefined) {
            return scrolled;
        }
        if (ListAction.is('Activate')(message.action)) {
            return selected.disabled === true ? scrolled : scrolled.emit(ListComponentEvent.Activated({ index: next.cursor, item: selected }));
        }
        return next.cursor === $.model.cursor ? scrolled : scrolled.emit(ListComponentEvent.SelectionChanged({ index: next.cursor, item: selected }));
    },
    subscriptions: ({ props }) => [(props.focused ?? true) && OpenTuiSubscription.shortcuts(shortcuts((action) => ListComponentMessage.Navigated({ action }), { vim: props.vim }))],
    view: (h, model) => {
        const tokens = h.props.tokens ?? TuiTokens.dark;
        return view(h, {
            items: h.props.items,
            cursor: model.cursor,
            focused: h.props.focused,
            tokens,
            scrollRef: listScrollRef,
            title: h.props.title,
            loadingText: h.props.loadingText,
            emptyText: h.props.emptyText,
            keyOf: (item) => item.id,
            onSelect: (index) => ListComponentMessage.Navigated({ action: ListAction.JumpTo({ index }) }),
            renderItem: (item, { selected, focused }) => {
                const activeStyle = selected ? tokens.selectedRowStyle(focused).text : tokens.textStyle('primary');
                const labelStyle = item.disabled === true ? tokens.textStyle('muted', { dim: true }) : activeStyle;
                return h.box.style({ flexDirection: 'row', gap: 1, flexGrow: 1 }).children(h.text.style(labelStyle).children(item.label), item.description !== undefined && h.text.style(tokens.textStyle('muted')).children(item.description));
            },
        });
    },
});

const SelectableList = {
    Action: ListAction,
    Item: ListItem,
    State: ListState,
    Message: ListComponentMessage,
    Event: ListComponentEvent,
    Component: SelectableListComponent,
    shortcuts,
    scrollCommand,
    view,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ListAction, ListItem, ListState, SelectableList, type ListComponentEvent, type ListComponentMessage, type ListItemRenderState, type ListShortcutOptions, type SelectableListViewOptions };
