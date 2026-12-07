import { OpenTui, OpenTuiCommand, OpenTuiSubscription } from '@effect/ui-opentui';
import { type ScrollBoxRenderable, TextAttributes } from '@opentui/core';
import { Array, Cause, Function, Match, Number, Option, Schema } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Component, type Renderer, UiSchema } from 'effect/ui';
import { TuiTokens } from '#/theme/tokens';

// --- [MODELS] --------------------------------------------------------------------------

const Action = UiSchema.TaggedEnum({ Move: { offset: Schema.Int }, Page: { offset: Schema.Int }, MoveFirst: {}, MoveLast: {}, Activate: {}, JumpTo: { index: Schema.Int } });

class Item extends Schema.Opaque<Item>()(Schema.Struct({ id: Schema.String, label: Schema.String, description: Schema.optionalKey(Schema.String), disabled: Schema.optionalKey(Schema.Boolean) })) {}

class State extends Schema.Opaque<State>()(Schema.Struct({ cursor: Schema.Int, scrollOffset: Schema.Int, pageSize: Schema.Int.check(Schema.isGreaterThanOrEqualTo(1)) })) {
    static readonly initial = (pageSize = 10): State => State.make({ cursor: 0, scrollOffset: 0, pageSize: Math.max(1, pageSize) });

    static readonly step = (state: State, { action, length, wrap = false }: { readonly action: (typeof Action)['Type']; readonly length: number; readonly wrap?: boolean | undefined }): State => {
        const last = Math.max(0, length - 1);
        const current = Number.clamp(state.cursor, { minimum: 0, maximum: last });
        const cursor = Number.clamp(
            Action.match(action, {
                Move: ({ offset }) => (wrap ? (current + offset + length) % length : current + offset),
                Page: ({ offset }) => current + offset * state.pageSize,
                MoveFirst: () => 0,
                MoveLast: () => last,
                Activate: () => current,
                JumpTo: ({ index }) => index,
            }),
            { minimum: 0, maximum: last },
        );
        const offset = Number.clamp(state.scrollOffset, { minimum: 0, maximum: Math.max(0, length - state.pageSize) });
        return State.make({ cursor, scrollOffset: cursor < offset ? cursor : Math.max(offset, cursor - state.pageSize + 1), pageSize: state.pageSize });
    };
}

const selection = { index: State.fields.cursor, item: Item } as const;
const Event = UiSchema.TaggedEnum({ SelectionChanged: selection, Activated: selection });

// --- [OPERATIONS] ----------------------------------------------------------------------

const shortcuts = <Msg>(map: (action: (typeof Action)['Type']) => Msg, { vim = true, whileTyping = false }: { readonly vim?: boolean | undefined; readonly whileTyping?: boolean | undefined } = {}) =>
    [
        { key: 'down', action: Action.Move({ offset: 1 }), label: 'next', repeat: true },
        { key: 'up', action: Action.Move({ offset: -1 }), label: 'prev', repeat: true },
        { key: 'pagedown', action: Action.Page({ offset: 1 }), label: 'page', repeat: true },
        { key: 'pageup', action: Action.Page({ offset: -1 }), label: 'page', repeat: true },
        { key: 'home', action: Action.MoveFirst(), label: 'top' },
        { key: 'end', action: Action.MoveLast(), label: 'bottom' },
        { key: 'return', action: Action.Activate(), label: 'open' },
        ...(vim
            ? [
                  { key: 'j', action: Action.Move({ offset: 1 }), label: 'next', repeat: true },
                  { key: 'k', action: Action.Move({ offset: -1 }), label: 'prev', repeat: true },
                  { key: 'g', action: Action.MoveFirst(), label: 'top' },
                  { key: 'g', shift: true, action: Action.MoveLast(), label: 'bottom' },
              ]
            : []),
    ].map(({ action, ...shortcut }) => ({ ...shortcut, message: map(action), whileTyping }));

const render = <Msg, T, E, R = never>(
    h: OpenTui.H<Msg>,
    options: {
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
    },
) => {
    const tokens = options.tokens ?? TuiTokens.dark;
    const focused = options.focused ?? true;
    const status = (text: string, { style, border }: { readonly style: OpenTui.TagStyleMap['text']; readonly border?: keyof TuiTokens['colors'] | undefined }) =>
        h.box
            .style({ ...tokens.panelStyle({ focused, border }), flexGrow: 1, padding: 1, height: options.height })
            .title(options.title)
            .children(h.text.style(style).children(text));
    const rows = (items: readonly T[], waiting: boolean) => {
        const cursor = Number.clamp(options.cursor, { minimum: 0, maximum: items.length - 1 });
        const scrollbox = h.scrollbox
            .style({ ...tokens.panelStyle({ focused }), flexGrow: 1, flexDirection: 'column', scrollY: true, height: options.height })
            .focused(focused)
            .title(waiting && options.title !== undefined ? `${options.title} (${options.refreshingText ?? 'refreshing'})` : options.title);
        return (options.scrollRef === undefined ? scrollbox : scrollbox.ref(options.scrollRef)).children(
            Array.isReadonlyArrayEmpty(items)
                ? h.box.style({ padding: 1 }).children(h.text.style(tokens.textStyle('muted')).children(options.emptyText ?? 'No items'))
                : items.map((item, index) => {
                      const selected = index === cursor;
                      const row = tokens.rowStyle({ selected, focused });
                      const box = h.box
                          .key(options.keyOf(item, index))
                          .style({ ...row.box, flexDirection: 'row', width: '100%', paddingX: 1, gap: 1 })
                          .children(h.text.style(row.text).children(row.marker), options.renderItem(item, { index, selected, focused }));
                      return options.onSelect === undefined ? box : box.on('mousedown', options.onSelect(index));
                  }),
        );
    };
    return AsyncResult.match(options.items, {
        onInitial: () => status(options.loadingText ?? 'Loading…', { style: tokens.textStyle('muted') }),
        onFailure: (failure) => {
            const message = options.renderError === undefined ? Cause.pretty(failure.cause) : options.renderError(failure);
            return Option.match(options.keepPreviousOnFailure === false ? Option.none() : failure.previousSuccess, {
                onNone: () => status(message, { style: tokens.textStyle('danger', TextAttributes.BOLD), border: 'borderDanger' }),
                onSome: (stale) => h.box.style({ flexGrow: 1, flexDirection: 'column', height: options.height }).children(h.box.style({ paddingX: 1 }).children(h.text.style(tokens.textStyle('danger', TextAttributes.BOLD)).children(message)), rows(stale.value, failure.waiting)),
            });
        },
        onSuccess: (success) => rows(success.value, success.waiting),
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const scrollRef = OpenTui.ref('selectable-list-scrollbox', 'scrollbox');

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
        const next = State.step($.model, { action, length: items.length, wrap: $.props.wrap });
        const scrolled = next.scrollOffset === $.model.scrollOffset ? $.set(next) : $.set(next).run(OpenTuiCommand.scrollTo(scrollRef, next.scrollOffset, () => Component.noop));
        return Option.match(Array.get(items, next.cursor), {
            onNone: () => scrolled,
            onSome: (item) =>
                Match.value({ activated: Action.is('Activate')(action), enabled: item.disabled !== true, moved: next.cursor !== $.model.cursor }).pipe(
                    Match.when({ activated: true, enabled: true }, () => scrolled.emit(Event.Activated({ index: next.cursor, item }))),
                    Match.when({ activated: false, moved: true }, () => scrolled.emit(Event.SelectionChanged({ index: next.cursor, item }))),
                    Match.orElse(() => scrolled),
                ),
        });
    },
    subscriptions: ({ props }) => [(props.focused ?? true) && OpenTuiSubscription.shortcuts(shortcuts(Function.identity, { vim: props.vim }))],
    view: (h, model) => {
        const tokens = h.props.tokens ?? TuiTokens.dark;
        return render(h, {
            ...h.props,
            cursor: model.cursor,
            tokens,
            scrollRef,
            keyOf: (item) => item.id,
            onSelect: (index) => Action.JumpTo({ index }),
            renderItem: (item, { selected, focused }) =>
                h.box
                    .style({ flexDirection: 'row', gap: 1, flexGrow: 1 })
                    .children(h.text.style(item.disabled === true ? tokens.textStyle('muted', TextAttributes.DIM) : tokens.rowStyle({ selected, focused }).text).children(item.label), item.description !== undefined && h.text.style(tokens.textStyle('muted')).children(item.description)),
        });
    },
});

const SelectableList = Object.assign(component, { Action, Item, State, Event, shortcuts, render });

// --- [EXPORTS] -------------------------------------------------------------------------

export { SelectableList };
