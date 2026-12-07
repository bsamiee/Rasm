import { OpenTui, OpenTuiCommand, OpenTuiSubscription } from '@effect/ui-opentui';
import type { ScrollBoxRenderable } from '@opentui/core';
import { Array, Cause, Option, Schema } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Component, type Renderer, UiSchema } from 'effect/ui';
import type { AppShell } from '#/patterns/shell';
import { TuiTokens } from '#/theme/tokens';

// --- [TYPES] ---------------------------------------------------------------------------

type ShortcutHint<Msg> = ReturnType<typeof AppShell.shortcuts<Msg>>[number];

interface RenderOptions<Msg, T, E, R = never> {
    readonly items: AsyncResult.AsyncResult<readonly T[], E>;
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
    readonly keyOf: (item: T, index: number) => string;
    readonly renderItem: (item: T, state: { readonly index: number; readonly selected: boolean; readonly focused: boolean }) => OpenTui.NoTextInput<Msg, R>;
    readonly renderError?: ((failure: AsyncResult.Failure<readonly T[], E>) => string) | undefined;
    readonly onSelect?: ((index: number) => Msg) | undefined;
}

// --- [MODELS] --------------------------------------------------------------------------

const Action = UiSchema.TaggedEnum({ MoveNext: {}, MovePrevious: {}, PageDown: {}, PageUp: {}, MoveFirst: {}, MoveLast: {}, Activate: {}, JumpTo: { index: Schema.Int } });

class Item extends Schema.Opaque<Item>()(Schema.Struct({ id: Schema.String, label: Schema.String, description: Schema.optionalKey(Schema.String), disabled: Schema.optionalKey(Schema.Boolean) })) {}

class State extends Schema.Opaque<State>()(Schema.Struct({ cursor: Schema.Int, scrollOffset: Schema.Int, pageSize: Schema.Int })) {
    static readonly initial = (pageSize = 10): State => State.make({ cursor: 0, scrollOffset: 0, pageSize: Math.max(1, pageSize) });

    static readonly step = (state: State, length: number, action: (typeof Action)['Type'], wrap = false): State => {
        if (length <= 0) {
            return State.make({ cursor: 0, scrollOffset: 0, pageSize: state.pageSize });
        }
        const maxIndex = length - 1;
        const current = clampIndex(state.cursor, maxIndex);
        const pageStep = Math.max(1, state.pageSize);
        const edge = (wrapped: number, clamped: number) => (wrap ? wrapped : clamped);
        const nextCursor = Action.match(action, {
            MoveNext: () => (current < maxIndex ? current + 1 : edge(0, maxIndex)),
            MovePrevious: () => (current > 0 ? current - 1 : edge(maxIndex, 0)),
            PageDown: () => Math.min(maxIndex, current + pageStep),
            PageUp: () => Math.max(0, current - pageStep),
            MoveFirst: () => 0,
            MoveLast: () => maxIndex,
            Activate: () => current,
            JumpTo: ({ index }) => clampIndex(index, maxIndex),
        });
        const boundedOffset = Math.min(state.scrollOffset, Math.max(0, length - pageStep));
        const nextOffset = nextCursor < boundedOffset ? nextCursor : Math.max(boundedOffset, nextCursor - pageStep + 1);
        return State.make({ cursor: nextCursor, scrollOffset: nextOffset, pageSize: state.pageSize });
    };
}

const Event = UiSchema.TaggedEnum({ SelectionChanged: { index: Schema.Int, item: Item }, Activated: { index: Schema.Int, item: Item } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const SHORTCUT_SPECS = [
    { key: 'down', action: Action.MoveNext(), label: 'next', repeat: true, vim: false },
    { key: 'j', action: Action.MoveNext(), label: 'next', repeat: true, vim: true },
    { key: 'up', action: Action.MovePrevious(), label: 'prev', repeat: true, vim: false },
    { key: 'k', action: Action.MovePrevious(), label: 'prev', repeat: true, vim: true },
    { key: 'pagedown', action: Action.PageDown(), label: 'page', repeat: true, vim: false },
    { key: 'pageup', action: Action.PageUp(), label: 'page', repeat: true, vim: false },
    { key: 'home', action: Action.MoveFirst(), label: 'top', repeat: false, vim: false },
    { key: 'g', action: Action.MoveFirst(), label: 'top', repeat: false, vim: true },
    { key: 'end', action: Action.MoveLast(), label: 'bottom', repeat: false, vim: false },
    { key: 'g', shift: true, action: Action.MoveLast(), label: 'bottom', repeat: false, vim: true },
    { key: 'return', action: Action.Activate(), label: 'open', repeat: false, vim: false },
] as const;

const clampIndex = (index: number, maxIndex: number): number => Math.max(0, Math.min(maxIndex, index));

const shortcuts = <Msg>(map: (action: (typeof Action)['Type']) => Msg, options?: { readonly vim?: boolean | undefined; readonly whileTyping?: boolean | undefined }): readonly ShortcutHint<Msg>[] => {
    const vim = options?.vim ?? true;
    const whileTyping = options?.whileTyping ?? false;
    return SHORTCUT_SPECS.filter((spec) => vim || !spec.vim).map((spec) => ({ key: spec.key, ...('shift' in spec ? { shift: spec.shift } : undefined), ...(spec.repeat ? { repeat: true } : undefined), message: map(spec.action), label: spec.label, whileTyping }));
};

const scrollCommand = <Msg>(ref: Renderer.Ref<ScrollBoxRenderable>, state: State, onScrolled: (result: OpenTuiCommand.Found) => Msg) => OpenTuiCommand.scrollTo(ref, state.scrollOffset, onScrolled);

const renderRows = <Msg, T, E, R>(h: OpenTui.H<Msg>, items: readonly T[], waiting: boolean, options: RenderOptions<Msg, T, E, R>, tokens: TuiTokens, focused: boolean) => {
    const clampedCursor = Array.isReadonlyArrayEmpty(items) ? 0 : clampIndex(options.cursor, items.length - 1);
    const title = waiting && options.title !== undefined ? `${options.title} (${options.refreshingText ?? 'refreshing'})` : options.title;
    const baseBox = h.scrollbox
        .style({ ...tokens.panelStyle({ focused }), flexGrow: 1, flexDirection: 'column', scrollY: true, ...(options.height === undefined ? undefined : { height: options.height }) })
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
                      .style({ ...rowStyle.box, flexDirection: 'row', width: '100%', paddingX: 1, gap: 1 })
                      .children(h.text.style(selected ? rowStyle.text : tokens.textStyle('muted')).children(selected ? tokens.chrome.selectionIndicator : ' '), options.renderItem(item, { index, selected, focused }));
                  return options.onSelect === undefined ? row : row.on('mousedown', options.onSelect(index));
              }),
          );
};

const render = <Msg, T, E, R = never>(h: OpenTui.H<Msg>, options: RenderOptions<Msg, T, E, R>) => {
    const tokens = options.tokens ?? TuiTokens.dark;
    const focused = options.focused ?? true;
    const heightStyle = options.height === undefined ? undefined : { height: options.height };
    const statusPanel = (text: string, role: 'muted' | 'danger') =>
        h.box
            .style({ ...tokens.panelStyle({ focused }), flexGrow: 1, padding: 1, ...(role === 'danger' && tokens.border.danger !== undefined ? { borderColor: tokens.border.danger } : undefined), ...heightStyle })
            .title(options.title)
            .children(h.text.style(tokens.textStyle(role, { bold: role === 'danger' })).children(text));
    return AsyncResult.match(options.items, {
        onInitial: () => statusPanel(options.loadingText ?? 'Loading…', 'muted'),
        onFailure: (failure) => {
            const errorText = options.renderError === undefined ? Cause.pretty(failure.cause) : options.renderError(failure);
            return Option.match(options.keepPreviousOnFailure === false ? Option.none() : failure.previousSuccess, {
                onNone: () => statusPanel(errorText, 'danger'),
                onSome: (stale) => h.box.style({ flexGrow: 1, flexDirection: 'column', ...heightStyle }).children(h.box.style({ paddingX: 1 }).children(h.text.style(tokens.textStyle('danger', { bold: true })).children(errorText)), renderRows(h, stale.value, failure.waiting, options, tokens, focused)),
            });
        },
        onSuccess: (success) => renderRows(h, success.value, success.waiting, options, tokens, focused),
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const listScrollRef = OpenTui.ref('selectable-list-scrollbox', 'scrollbox');

const component = OpenTui.component({
    name: 'SelectableList',
    props: Schema.Struct({
        items: AsyncResult.Schema({ success: Schema.Array(Item), error: Schema.String }),
        title: Schema.optionalKey(Schema.String),
        focused: Schema.optionalKey(Schema.Boolean),
        pageSize: Schema.optionalKey(Schema.Int),
        wrap: Schema.optionalKey(Schema.Boolean),
        vim: Schema.optionalKey(Schema.Boolean),
        loadingText: Schema.optionalKey(Schema.String),
        emptyText: Schema.optionalKey(Schema.String),
        tokens: Schema.optionalKey(TuiTokens),
    }),
    model: State,
    message: Action,
    events: Event,
}).make({
    init: ($) => State.initial($.props.pageSize),
    update: ($, action) => {
        const items = $.props.items.pipe(AsyncResult.value, Option.getOrElse(Array.empty<Item>));
        const next = State.step($.model, items.length, action, $.props.wrap === true);
        const selected = items[next.cursor];
        const scrolled = next.scrollOffset === $.model.scrollOffset ? $.set(next) : $.set(next).run(scrollCommand(listScrollRef, next, () => Component.noop));
        if (selected === undefined) {
            return scrolled;
        }
        if (Action.is('Activate')(action)) {
            return selected.disabled === true ? scrolled : scrolled.emit(Event.Activated({ index: next.cursor, item: selected }));
        }
        return next.cursor === $.model.cursor ? scrolled : scrolled.emit(Event.SelectionChanged({ index: next.cursor, item: selected }));
    },
    subscriptions: ({ props }) => [(props.focused ?? true) && OpenTuiSubscription.shortcuts(shortcuts((action) => action, { vim: props.vim }))],
    view: (h, model) => {
        const tokens = h.props.tokens ?? TuiTokens.dark;
        return render(h, {
            ...h.props,
            cursor: model.cursor,
            tokens,
            scrollRef: listScrollRef,
            keyOf: (item) => item.id,
            onSelect: (index) => Action.JumpTo({ index }),
            renderItem: (item, { selected, focused }) => {
                const activeStyle = selected ? tokens.selectedRowStyle(focused).text : tokens.textStyle('primary');
                const labelStyle = item.disabled === true ? tokens.textStyle('muted', { dim: true }) : activeStyle;
                return h.box.style({ flexDirection: 'row', gap: 1, flexGrow: 1 }).children(h.text.style(labelStyle).children(item.label), item.description !== undefined && h.text.style(tokens.textStyle('muted')).children(item.description));
            },
        });
    },
});

const SelectableList = Object.assign(component, { Action, Item, State, Event, shortcuts, scrollCommand, render });

// --- [EXPORTS] -------------------------------------------------------------------------

export { SelectableList };
