import { Query } from '@rasm/search/query';
import { Scripting } from '@rasm/web-extension/scripting';
import { BitmapCanvas } from '@rasm/web-media/view/bitmap-canvas';
import { Picture } from '@rasm/web-media/view/picture';
import { FocusStrip } from '@rasm/web-ui/collection/focus-strip';
import { KeyboardSession } from '@rasm/web-ui/interaction/keyboard-session';
import { Array, Duration, Effect, Function, Layer, Number, Option, Predicate, Queue, Record, Result, Schema, Stream } from 'effect';
import { Command, Component, Mount, Subscription, UiSchema } from 'effect/ui';
import { BrowserHost, Html, HtmlCommand, HtmlKeyboard, HtmlSubscription } from 'effect/ui/html';
import { makeCombobox } from 'effect/ui/kit';
import type messages from '#/_locales/en/messages.json';
import { Defaults } from '#/defaults';
import { Message } from '#/message';
import { Rank } from '#/rank';

// --- [TYPES] ---------------------------------------------------------------------------

type PortSink = {
    readonly send: (message: typeof Message.ViewOut.Type) => void;
    readonly incoming: Stream.Stream<typeof Message.ViewIn.Type>;
    readonly rtl: boolean;
};

type SearchResult = ReturnType<typeof Rank.query>[number];

// --- [CONSTANTS] -----------------------------------------------------------------------

const HERO_WIDTH = 224;
const NEIGHBOR_SCALE = 0.825;
const HERO_GAP = 14;
const OUTER_GAP = 10;
const SPLIT_GAP = 4;
const DEFAULT_STRIP_WIDTH = 1040;
const POPUP_MAX_SLOTS = 200;
const SESSION_OPTIONS = KeyboardSession.Options.make({ armDelay: Duration.millis(Defaults.armDelayMs) });
const DECORATIVE_ALT = Picture.Alt.cases.Decorative.make({});
const PRINTABLE = /^[\p{L}\p{Nd}/:.\-_]$/u;
const DIGIT_KEY = /^Digit(?<digit>[1-9])$/u;
const BARE_MODIFIERS = new Set(['Alt', 'Control', 'Meta', 'Shift']);

const QueryInputRef = Html.ref('VaraqQuery', 'input');
const ActionInputRef = Html.ref('VaraqActions', 'input');

// --- [MODELS] --------------------------------------------------------------------------

const SwitcherProps = Schema.Struct({ mode: Message.Mode });

const ActionId = Schema.Literals(['switch', 'restore', 'split', 'unsplit', 'mute', 'pin', 'duplicate', 'freeze', 'copy', 'close']);

const ACTION_SHORTCUTS = {
    switch: '⏎',
    restore: '⏎',
    split: '⌥⏎',
    unsplit: '⌥⏎',
    mute: '^M',
    pin: '^P',
    duplicate: '^D',
    freeze: '^S',
    copy: '⌘C',
    close: '^W',
} as const satisfies Record<typeof ActionId.Type, string>;

const ActionCombobox = makeCombobox({ value: ActionId });

class Model extends Schema.Opaque<Model>()(
    Schema.Struct({
        mode: Message.Mode,
        ready: Schema.Boolean,
        hostTabId: Schema.Int,
        hostWindowId: Schema.Int,
        tabs: Schema.Array(Rank.Tab),
        closed: Schema.Array(Rank.Closed),
        session: KeyboardSession.State,
        query: Schema.String,
        activeKey: Schema.Option(Schema.String),
        previousKeys: Schema.Array(Schema.String),
        windowRange: Schema.Struct({ start: Schema.Int, end: Schema.Int, beforeCount: Schema.Int, afterCount: Schema.Int }),
        stripWidth: Schema.Finite,
        pointerArmed: Schema.Boolean,
        pointerLast: Schema.Option(Schema.Struct({ x: Schema.Finite, y: Schema.Finite })),
        actionsOpen: Schema.Boolean,
        actionsQuery: Schema.String,
        thumbs: Schema.Record(Schema.String, Schema.instanceOf(Blob)),
    }),
) {}

const Msg = UiSchema.TaggedEnum({
    Initialized: {
        mode: Message.Mode,
        hostTabId: Schema.Int,
        hostWindowId: Schema.Int,
        by: Schema.Int,
        held: Schema.Boolean,
        revealed: Schema.Boolean,
        tabs: Schema.Array(Rank.Tab),
        closed: Schema.Array(Rank.Closed),
    },
    Painted: {},
    Measured: { width: Schema.Finite },
    Stepped: { by: Schema.Int },
    UnlatchStep: { by: Schema.Int },
    Paged: { direction: Schema.Literals([-1, 1]) },
    Jumped: { ordinal: Schema.Int },
    SelectedKey: { key: Schema.String, source: Schema.Literals(['keyboard', 'pointer']) },
    PointerMoved: { x: Schema.Finite, y: Schema.Finite },
    Revealed: {},
    ModifierReleased: {},
    QueryEdited: { query: Schema.String },
    TypedChar: { char: Schema.String },
    ResolveKey: { code: Schema.String },
    LatchedNow: {},
    KeyReleased: { alt: Schema.Boolean, ctrl: Schema.Boolean, meta: Schema.Boolean },
    CommittedKey: { key: Schema.String, reason: Schema.Literals(['enter', 'click']) },
    CommittedCurrent: { reason: Schema.Literals(['enter', 'click']) },
    Cancelled: { reason: Schema.Literals(['escape', 'blur']) },
    FocusedWindow: {},
    UpdatedSnapshot: { tabs: Schema.Array(Rank.Tab), closed: Schema.Array(Rank.Closed) },
    ThumbReceived: { url: Schema.String, blob: Schema.instanceOf(Blob) },
    ToggledActions: {},
    ClosedActions: {},
    ActionsQueryEdited: { query: Schema.String },
    ToggleSplit: {},
    RanAction: { action: ActionId },
    RemoteClosed: {},
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const msg = (key: keyof typeof messages): string => browser.i18n.getMessage(key);

const slotsFor = (mode: typeof Message.Mode.Type, stripWidth: number): number => (mode === 'popup' ? POPUP_MAX_SLOTS : Number.clamp(Math.floor((stripWidth - 24 - HERO_WIDTH) / (HERO_WIDTH * NEIGHBOR_SCALE + 12)) + 1, { minimum: 1, maximum: 5 }));

const targetOf = Rank.Entry.match({
    Open: ({ tab }) => Message.Target.cases.Tab.make({ tabId: tab.id, windowId: tab.windowId }),
    Closed: ({ closed }) => Message.Target.cases.Closed.make({ sessionId: closed.sessionId }),
});

const urlOf = Rank.Entry.match({
    Open: ({ tab }) => tab.url,
    Closed: ({ closed }) => closed.url,
});

const splitIdOf = Rank.Entry.match({
    Open: ({ tab }) => tab.splitViewId,
    Closed: () => Rank.SPLIT_VIEW_ID_NONE,
});

const isHeldState = KeyboardSession.State.isAnyOf(['Holding', 'Arming']);

const ACTIONS_KEYS = HtmlKeyboard.shortcuts([
    { key: 'Escape', whileTyping: true, message: Msg.ClosedActions() },
    { key: 'k', mod: true, whileTyping: true, message: Msg.ClosedActions() },
]);

const BASE_KEYS = HtmlKeyboard.shortcuts([
    { key: 'Escape', whileTyping: true, message: Msg.Cancelled({ reason: 'escape' }) },
    { key: 'Escape', alt: true, whileTyping: true, message: Msg.Cancelled({ reason: 'escape' }) },
    { key: 'k', mod: true, whileTyping: true, message: Msg.ToggledActions() },
    { key: 'Tab', alt: true, shift: false, whileTyping: true, repeat: true, message: Msg.UnlatchStep({ by: 1 }) },
    { key: 'Tab', alt: true, shift: true, whileTyping: true, repeat: true, message: Msg.UnlatchStep({ by: -1 }) },
    { key: 'Enter', alt: true, whileTyping: true, message: Msg.ToggleSplit() },
    { key: 'Enter', whileTyping: true, message: Msg.CommittedCurrent({ reason: 'enter' }) },
    { key: 'Tab', shift: false, whileTyping: true, repeat: true, message: Msg.Stepped({ by: 1 }) },
    { key: 'Tab', shift: true, whileTyping: true, repeat: true, message: Msg.Stepped({ by: -1 }) },
    { key: 'ArrowDown', whileTyping: true, repeat: true, message: Msg.Stepped({ by: 1 }) },
    { key: 'ArrowDown', alt: true, whileTyping: true, repeat: true, message: Msg.Stepped({ by: 1 }) },
    { key: 'ArrowUp', whileTyping: true, repeat: true, message: Msg.Stepped({ by: -1 }) },
    { key: 'ArrowUp', alt: true, whileTyping: true, repeat: true, message: Msg.Stepped({ by: -1 }) },
    { key: 'm', ctrl: true, whileTyping: true, message: Msg.RanAction({ action: 'mute' }) },
    { key: 'p', ctrl: true, whileTyping: true, message: Msg.RanAction({ action: 'pin' }) },
    { key: 'd', ctrl: true, whileTyping: true, message: Msg.RanAction({ action: 'duplicate' }) },
    { key: 's', ctrl: true, whileTyping: true, message: Msg.RanAction({ action: 'freeze' }) },
    { key: 'w', ctrl: true, whileTyping: true, message: Msg.RanAction({ action: 'close' }) },
    { key: 'Backspace', meta: true, whileTyping: true, message: Msg.RanAction({ action: 'close' }) },
]);

const computeSplitGeometry = ({ placed, results, rtl }: { readonly placed: ReturnType<typeof FocusStrip.place>; readonly results: readonly SearchResult[]; readonly rtl: boolean }) => {
    const visible = Array.getSomes(placed.items.map((item) => Option.map(Array.get(results, item.index), (result) => ({ ...item, result }))));
    const sign = rtl ? -1 : 1;
    const pairs = Array.window(visible, 2).flatMap(([left, right]) => {
        const splitViewId = splitIdOf(left.result.entry);
        return splitViewId !== Rank.SPLIT_VIEW_ID_NONE && splitViewId === splitIdOf(right.result.entry) ? [{ left, right, splitViewId, shift: ((left.active || right.active ? HERO_GAP : OUTER_GAP) - SPLIT_GAP) / 2 }] : [];
    });
    const nudgeBySlot = Array.reduce(pairs, Record.empty<string, number>(), (acc, { left, right, shift }) => ({
        ...acc,
        [`${left.slot}`]: (acc[`${left.slot}`] ?? 0) + shift * sign,
        [`${right.slot}`]: (acc[`${right.slot}`] ?? 0) - shift * sign,
    }));
    const bridges = pairs.map(({ left, right, splitViewId }) => {
        const leftCenter = left.x + (nudgeBySlot[`${left.slot}`] ?? 0);
        const rightCenter = right.x + (nudgeBySlot[`${right.slot}`] ?? 0);
        const leftEdge = Number.min(leftCenter - (HERO_WIDTH * left.scale) / 2, rightCenter - (HERO_WIDTH * right.scale) / 2) + 8;
        const rightEdge = Number.max(leftCenter + (HERO_WIDTH * left.scale) / 2, rightCenter + (HERO_WIDTH * right.scale) / 2) - 8;
        return { splitViewId, centerX: (leftEdge + rightEdge) / 2, width: Number.max(0, rightEdge - leftEdge) };
    });
    return {
        visible: visible.map((item) => ({ ...item, x: item.x + (nudgeBySlot[`${item.slot}`] ?? 0) })),
        bridges,
    };
};

// --- [SERVICES] ------------------------------------------------------------------------

class ResolveKey extends Command.Service<ResolveKey>()('Varaq.resolveKey', {
    args: { code: Schema.String },
    success: Schema.Option(Schema.String),
}) {}

const makeComponent = (sink: PortSink) => {
    const indexCache = new WeakMap<readonly (typeof Rank.Tab.Type)[], { readonly closed: readonly (typeof Rank.Closed.Type)[]; readonly hostWindowId: number; readonly index: ReturnType<typeof Rank.index> }>();

    const searchModel = (model: Model): readonly SearchResult[] => {
        const hit = indexCache.get(model.tabs);
        const entry = hit !== undefined && hit.closed === model.closed && hit.hostWindowId === model.hostWindowId ? hit : { closed: model.closed, hostWindowId: model.hostWindowId, index: Rank.index({ open: model.tabs, closed: model.closed, hostWindowId: model.hostWindowId }) };
        indexCache.set(model.tabs, entry);
        return Rank.query(entry.index, model.query);
    };

    const sendOut = Command.make('Varaq.sendOut', { args: { payload: Message.ViewOut } }, ({ payload }) => Effect.sync(() => sink.send(payload)).pipe(Effect.as(Component.noop)));
    const closeSelf = Command.make('Varaq.closeSelf', { args: {} }, () => Effect.sync(() => globalThis.close()).pipe(Effect.as(Component.noop)));
    const copyUrl = Command.make('Varaq.copyUrl', { args: { url: Schema.String } }, ({ url }) => Effect.tryPromise({ try: () => navigator.clipboard.writeText(url), catch: Function.constVoid }).pipe(Effect.ignore, Effect.as(Component.noop)));
    const focusQuery = HtmlCommand.focus(QueryInputRef, () => Component.noop);
    const focusActions = HtmlCommand.focus(ActionInputRef, () => Component.noop);

    const ObserveMonolith = Mount.makeStream('VaraqMonolithObserver', { args: {} }, (node: HTMLDivElement) =>
        Stream.callback<typeof Msg.Type>((queue) => {
            const emitSize = (entry?: ResizeObserverEntry): void => {
                const block = Math.ceil(entry?.borderBoxSize[0]?.blockSize ?? node.getBoundingClientRect().height);
                const inline = Math.round(entry?.borderBoxSize[0]?.inlineSize ?? node.getBoundingClientRect().width);
                if (block > 0) {
                    sink.send(Message.ViewOut.cases.Resize.make({ panelBlock: block }));
                }
                if (inline > 0) {
                    Queue.offerUnsafe(queue, Msg.Measured({ width: inline }));
                }
            };
            const observer = new ResizeObserver((entries) => emitSize(entries[0]));
            return Effect.acquireRelease(
                Effect.sync(() => {
                    observer.observe(node);
                    emitSize();
                }),
                () => Effect.sync(() => observer.disconnect()),
            );
        }),
    );

    const PortSubscription = Subscription.make(
        'varaq-port',
        Stream.filterMap(sink.incoming, (incoming) =>
            Message.ViewIn.match(incoming, {
                Init: ({ mode, hostTabId, hostWindowId, by, held, revealed, tabs, closed }) => Result.succeed(Msg.Initialized({ mode, hostTabId, hostWindowId, by, held, revealed, tabs, closed })),
                Step: ({ by }) => Result.succeed(Msg.Stepped({ by })),
                Reveal: () => Result.succeed(Msg.Revealed()),
                Released: () => Result.succeed(Msg.ModifierReleased()),
                Theme: () => Result.failVoid,
                Updated: ({ tabs, closed }) => Result.succeed(Msg.UpdatedSnapshot({ tabs, closed })),
                Thumb: ({ url, blob }) => Result.succeed(Msg.ThumbReceived({ url, blob })),
                Close: () => Result.succeed(Msg.RemoteClosed()),
            }),
        ),
    );

    const reconcileSelection = (model: Model, desiredKey: Option.Option<string>, previousKeys = model.previousKeys) => {
        const keys = searchModel(model).map(({ entry }) => Rank.entryKey(entry));
        const activeKey = FocusStrip.reconcile(keys, desiredKey, previousKeys);
        const activeIndex = Option.match(activeKey, { onNone: () => 0, onSome: (key) => Number.max(0, keys.indexOf(key)) });
        const windowRange = FocusStrip.window({ count: keys.length, active: activeIndex, slots: slotsFor(model.mode, model.stripWidth), mode: 'spatial-anchor', previous: model.windowRange });
        return { activeKey, previousKeys: keys, windowRange };
    };

    return Html.component({
        name: 'VaraqSwitcher',
        props: SwitcherProps,
        model: Model,
        message: Msg,
    }).make({
        init: ($) =>
            Model.make({
                mode: $.props.mode,
                ready: false,
                hostTabId: -1,
                hostWindowId: -1,
                tabs: [],
                closed: [],
                session: $.props.mode === 'popup' ? KeyboardSession.State.cases.Latched.make({ query: '' }) : KeyboardSession.initial,
                query: '',
                activeKey: Option.none(),
                previousKeys: [],
                windowRange: { start: 0, end: 0, beforeCount: 0, afterCount: 0 },
                stripWidth: DEFAULT_STRIP_WIDTH,
                pointerArmed: false,
                pointerLast: Option.none(),
                actionsOpen: false,
                actionsQuery: '',
                thumbs: {},
            }),
        subscriptions: ({ model }) => [
            PortSubscription,
            HtmlSubscription.onWindow('focus', Msg.FocusedWindow()),
            model.mode === 'overlay' && HtmlSubscription.onWindow('blur', Msg.Cancelled({ reason: 'blur' })),
            HtmlSubscription.onDocument(
                'keydown',
                (payload): typeof Msg.Type | undefined => {
                    if (payload.composing) {
                        return undefined;
                    }
                    if (model.actionsOpen) {
                        return ACTIONS_KEYS(payload);
                    }
                    const matched = BASE_KEYS(payload);
                    if (matched !== undefined) {
                        return matched;
                    }
                    const isHeld = isHeldState(model.session);
                    const mod = payload.meta || payload.ctrl;
                    if ((payload.key === 'ArrowRight' || payload.key === 'ArrowLeft') && !mod && (model.query === '' || isHeld)) {
                        return Msg.Stepped({ by: (payload.key === 'ArrowRight' ? 1 : -1) * (sink.rtl ? -1 : 1) });
                    }
                    if (isHeld && (payload.key === 'Backspace' || payload.key === 'Delete')) {
                        return Msg.RanAction({ action: 'close' });
                    }
                    if (payload.meta && !payload.ctrl && !payload.alt && payload.key.toLowerCase() === 'c' && model.query === '') {
                        return Msg.RanAction({ action: 'copy' });
                    }
                    const digit = mod && !payload.alt ? DIGIT_KEY.exec(payload.code)?.groups?.['digit'] : undefined;
                    if (digit !== undefined) {
                        return Msg.Jumped({ ordinal: Number.Number.parseInt(digit, 10) });
                    }
                    return isHeld && !mod && !BARE_MODIFIERS.has(payload.key) ? Msg.ResolveKey({ code: payload.code }) : undefined;
                },
                { capture: true, preventDefault: true },
            ),
            HtmlSubscription.onDocument('keyup', ({ alt, ctrl, meta }) => Msg.KeyReleased({ alt, ctrl, meta }), { capture: true }),
        ],
        update: ($, message) => {
            const closeCmd = $.model.mode === 'popup' ? [closeSelf.make({})] : [];
            const cancel = (reason: 'escape' | 'blur') => $.evolve({ session: KeyboardSession.State.cases.Cancelled.make({ reason }), actionsOpen: false }).run(sendOut.make({ payload: Message.ViewOut.cases.Cancel.make({}) }), ...closeCmd);
            const commit = (key: Option.Option<string>, reason: 'enter' | 'click' | 'release') =>
                Option.flatMap(key, (wanted) => Array.findFirst(searchModel($.model), ({ entry }) => Rank.entryKey(entry) === wanted)).pipe(
                    Option.match({
                        onNone: () => cancel('escape'),
                        onSome: ({ entry }) => $.evolve({ session: KeyboardSession.State.cases.Committed.make({ reason }) }).run(sendOut.make({ payload: Message.ViewOut.cases.Commit.make({ target: targetOf(entry) }) }), ...closeCmd),
                    }),
                );
            const stepBy = (delta: number, nextSession = $.model.session) => {
                const keys = searchModel($.model).map(({ entry }) => Rank.entryKey(entry));
                const nextKey = FocusStrip.step(keys, { activeId: $.model.activeKey, delta, rtl: false, wrap: true });
                return $.evolve({ ...reconcileSelection($.model, nextKey, keys), session: nextSession, pointerArmed: false });
            };
            const setQuery = (nextQuery: string, focus: boolean) => {
                const wasLatched = KeyboardSession.State.guards.Latched($.model.session);
                const session = KeyboardSession.State.cases.Latched.make({ query: nextQuery });
                const nextModel = Model.make({ ...$.model, query: nextQuery, session });
                return $.evolve({ ...reconcileSelection(nextModel, Option.none(), $.model.previousKeys), query: nextQuery, session }).run(...(wasLatched ? [] : [sendOut.make({ payload: Message.ViewOut.cases.Latched.make({}) })]), ...(focus ? [focusQuery] : []));
            };
            const runAction = (action: typeof ActionId.Type) =>
                Option.flatMap($.model.activeKey, (wanted) => Array.findFirst(searchModel($.model), ({ entry }) => Rank.entryKey(entry) === wanted)).pipe(
                    Option.match({
                        onNone: () => $.evolve({ actionsOpen: false, actionsQuery: '' }),
                        onSome: ({ entry }) => {
                            if (action === 'switch' || action === 'restore') {
                                return commit($.model.activeKey, 'enter');
                            }
                            if (action === 'copy') {
                                return $.evolve({ actionsOpen: false, actionsQuery: '' }).run(copyUrl.make({ url: urlOf(entry) }), focusQuery);
                            }
                            return Rank.Entry.match(entry, {
                                Closed: () => $.evolve({ actionsOpen: false, actionsQuery: '' }),
                                Open: ({ tab }) => $.evolve({ actionsOpen: false, actionsQuery: '' }).run(sendOut.make({ payload: Message.ViewOut.cases.Action.make({ kind: action, tabId: tab.id }) }), focusQuery),
                            });
                        },
                    }),
                );

            return Msg.match(message, {
                Initialized: ({ mode, hostTabId, hostWindowId, by, held, revealed, tabs, closed }) => {
                    const heldSession = revealed ? KeyboardSession.State.cases.Holding.make({ revealedAt: 0 }) : KeyboardSession.State.cases.Arming.make({ startedAt: 0 });
                    const session = mode === 'popup' || !held ? KeyboardSession.State.cases.Latched.make({ query: '' }) : heldSession;
                    const baseModel = Model.make({ ...$.model, mode, hostTabId, hostWindowId, tabs, closed, session, query: '', ready: false });
                    const keys = searchModel(baseModel).map(({ entry }) => Rank.entryKey(entry));
                    const activeKey = Array.match(keys, {
                        onEmpty: Option.none,
                        onNonEmpty: (present) => {
                            const raw = by > 0 && tabs[0]?.id !== hostTabId ? by - 1 : by;
                            return Array.get(present, ((raw % present.length) + present.length) % present.length);
                        },
                    });
                    return $.set(Model.make({ ...baseModel, ...reconcileSelection(baseModel, activeKey, keys) })).run(
                        HtmlCommand.waitForPaint(() => Msg.Painted()),
                        focusQuery,
                    );
                },
                Painted: () => $.evolve({ ready: true }),
                Measured: ({ width }) => {
                    const nextModel = Model.make({ ...$.model, stripWidth: width });
                    return $.set(Model.make({ ...nextModel, ...reconcileSelection(nextModel, nextModel.activeKey) }));
                },
                Stepped: ({ by }) => stepBy(by, KeyboardSession.transition($.model.session, KeyboardSession.Event.cases.Invoked.make({ at: 0 }), SESSION_OPTIONS).state),
                UnlatchStep: ({ by }) => {
                    const wasLatched = KeyboardSession.State.guards.Latched($.model.session);
                    return stepBy(by, KeyboardSession.State.cases.Holding.make({ revealedAt: 0 })).run(...(wasLatched ? [sendOut.make({ payload: Message.ViewOut.cases.Unlatched.make({}) })] : []));
                },
                Paged: ({ direction }) => {
                    const keys = searchModel($.model).map(({ entry }) => Rank.entryKey(entry));
                    const nextKey = FocusStrip.step(keys, { activeId: $.model.activeKey, delta: direction * slotsFor($.model.mode, $.model.stripWidth), rtl: false, wrap: false });
                    return $.evolve({ ...reconcileSelection($.model, nextKey, keys), pointerArmed: false });
                },
                Jumped: ({ ordinal }) =>
                    Option.match(
                        Array.get(
                            searchModel($.model).map(({ entry }) => Rank.entryKey(entry)),
                            ordinal - 1,
                        ),
                        {
                            onNone: () => $.model,
                            onSome: (foundKey) => commit(Option.some(foundKey), 'enter'),
                        },
                    ),
                SelectedKey: ({ key, source }) => (source === 'keyboard' || $.model.pointerArmed ? $.evolve({ ...reconcileSelection($.model, Option.some(key)), pointerArmed: source === 'keyboard' ? false : $.model.pointerArmed }) : $.model),
                PointerMoved: ({ x, y }) => $.evolve({ pointerArmed: Option.exists($.model.pointerLast, (last) => last.x !== x || last.y !== y), pointerLast: Option.some({ x, y }) }),
                Revealed: () => $.evolve({ session: KeyboardSession.transition($.model.session, KeyboardSession.Event.cases.ArmElapsed.make({ at: Defaults.armDelayMs }), SESSION_OPTIONS).state }),
                ModifierReleased: () => (KeyboardSession.State.guards.Committed(KeyboardSession.transition($.model.session, KeyboardSession.Event.cases.ModifierReleased.make({}), SESSION_OPTIONS).state) ? commit($.model.activeKey, 'release') : $.model),
                QueryEdited: ({ query }) => setQuery(query, false),
                TypedChar: ({ char }) => setQuery(`${$.model.query}${char}`, true),
                ResolveKey: ({ code }) => $.run(Command.map(ResolveKey.make({ code }), Option.match({ onNone: () => Component.noop, onSome: (char) => (PRINTABLE.test(char) ? Msg.TypedChar({ char }) : Component.noop) }))),
                LatchedNow: () => setQuery($.model.query, true),
                KeyReleased: ({ alt, ctrl, meta }) => (!KeyboardSession.modifiersHeld({ altKey: alt, ctrlKey: ctrl, metaKey: meta }) && isHeldState($.model.session) ? commit($.model.activeKey, 'release') : $.model),
                CommittedKey: ({ key, reason }) => commit(Option.some(key), reason),
                CommittedCurrent: ({ reason }) => commit($.model.activeKey, reason),
                Cancelled: ({ reason }) => cancel(reason),
                FocusedWindow: () => $.run($.model.actionsOpen ? focusActions : focusQuery),
                UpdatedSnapshot: ({ tabs, closed }) => {
                    const nextModel = Model.make({ ...$.model, tabs, closed });
                    return $.set(Model.make({ ...nextModel, ...reconcileSelection(nextModel, $.model.activeKey) }));
                },
                ThumbReceived: ({ url, blob }) => $.evolve({ thumbs: { ...$.model.thumbs, [url]: blob } }),
                ToggledActions: () => $.evolve({ actionsOpen: !$.model.actionsOpen, actionsQuery: '' }).run($.model.actionsOpen ? focusQuery : focusActions),
                ClosedActions: () => $.evolve({ actionsOpen: false, actionsQuery: '' }).run(focusQuery),
                ActionsQueryEdited: ({ query }) => $.evolve({ actionsQuery: query }),
                ToggleSplit: () =>
                    Option.flatMap($.model.activeKey, (wanted) => Array.findFirst(searchModel($.model), ({ entry }) => Rank.entryKey(entry) === wanted)).pipe(
                        Option.match({
                            onNone: () => $.model,
                            onSome: ({ entry }) => Rank.Entry.match(entry, { Closed: () => $.model, Open: ({ tab }) => runAction(tab.splitViewId === Rank.SPLIT_VIEW_ID_NONE ? 'split' : 'unsplit') }),
                        }),
                    ),
                RanAction: ({ action }) => runAction(action),
                RemoteClosed: () => ($.model.mode === 'popup' ? $.run(closeSelf.make({})) : $.model),
            });
        },
        view: (h, model) => {
            const results = searchModel(model);
            const keys = results.map(({ entry }) => Rank.entryKey(entry));
            const activeIndex = Option.match(model.activeKey, { onNone: () => 0, onSome: (key) => Number.max(0, keys.indexOf(key)) });
            const activeResult = Array.get(results, activeIndex);
            const isLatched = KeyboardSession.State.guards.Latched(model.session);
            const layout = FocusStrip.Layout.make({ heroWidth: HERO_WIDTH, neighborScale: NEIGHBOR_SCALE, heroGap: HERO_GAP, outerGap: OUTER_GAP, mode: 'spatial-anchor', slots: slotsFor(model.mode, model.stripWidth) });
            const placed = FocusStrip.place(layout, { count: results.length, active: activeIndex, window: model.windowRange, rtl: sink.rtl });
            const { visible, bridges } = computeSplitGeometry({ placed, results, rtl: sink.rtl });
            const activeId = Option.match(model.activeKey, { onNone: () => undefined, onSome: (key) => `card-${key}` });
            const highlight = (text: string, spans: readonly (readonly [number, number])[]) => Query.segments(text, spans).map(({ text: part, matched }, index) => (matched ? h.mark.key(`${index}`).class('match').children(part) : part));

            const actionItems: readonly { readonly value: typeof ActionId.Type; readonly label: string }[] = Option.match(activeResult, {
                onNone: Array.empty,
                onSome: ({ entry }) =>
                    Rank.Entry.match(entry, {
                        Closed: () => [
                            { value: 'restore' as const, label: msg('action_restore') },
                            { value: 'copy' as const, label: msg('action_copy_url') },
                        ],
                        Open: ({ tab }) => {
                            const splittable = Array.findFirst(model.tabs, ({ id }) => id === model.hostTabId).pipe(
                                Option.exists((host) => host.id !== tab.id && host.windowId === tab.windowId && host.pinned === tab.pinned && host.groupId === tab.groupId && host.splitViewId === Rank.SPLIT_VIEW_ID_NONE && tab.splitViewId === Rank.SPLIT_VIEW_ID_NONE),
                            );
                            return [
                                { value: 'switch' as const, label: msg('action_switch') },
                                ...(tab.splitViewId === Rank.SPLIT_VIEW_ID_NONE ? [] : [{ value: 'unsplit' as const, label: msg('action_unsplit') }]),
                                ...(tab.splitViewId === Rank.SPLIT_VIEW_ID_NONE && splittable ? [{ value: 'split' as const, label: msg('action_split') }] : []),
                                { value: 'mute' as const, label: msg(tab.muted ? 'action_unmute' : 'action_mute') },
                                { value: 'pin' as const, label: msg(tab.pinned ? 'action_unpin' : 'action_pin') },
                                { value: 'duplicate' as const, label: msg('action_duplicate') },
                                ...(tab.active || tab.asleep ? [] : [{ value: 'freeze' as const, label: msg('action_sleep') }]),
                                { value: 'copy' as const, label: msg('action_copy_url') },
                                { value: 'close' as const, label: msg('action_close') },
                            ];
                        },
                    }),
            });

            const overflowChip = ({ edge, count, direction, label }: { readonly edge: 'prev' | 'next'; readonly count: number; readonly direction: -1 | 1; readonly label: string }) =>
                h.button
                    .class(`overflow-chip ${edge}`)
                    .attrs({ type: 'button', 'aria-label': label, 'data-empty': count === 0 ? 'true' : undefined, 'aria-hidden': count === 0 ? 'true' : undefined, tabindex: count === 0 ? '-1' : '0' })
                    .disabled(count === 0)
                    .on('click', Msg.Paged({ direction }))
                    .children(h.span.children((edge === 'prev') === sink.rtl ? `${count} ›` : `‹ ${count}`));

            const renderCard = ({ result, x, scale, active }: (typeof visible)[number]) => {
                const key = Rank.entryKey(result.entry);
                const url = urlOf(result.entry);
                const meta = Rank.Entry.match(result.entry, {
                    Closed: ({ closed }) => ({ title: closed.title, host: closed.host, pinned: false, audible: false, muted: false, asleep: false, groupColor: undefined }),
                    Open: ({ tab }) => ({ title: tab.title, host: tab.host, pinned: tab.pinned, audible: tab.audible, muted: tab.muted, asleep: tab.asleep, groupColor: tab.groupColor }),
                });
                return h.div
                    .key(key)
                    .class('card')
                    .attrs({ id: `card-${key}`, role: 'option', 'aria-selected': `${active}`, 'data-asleep': meta.asleep ? 'true' : undefined })
                    .style(model.mode === 'overlay' ? { translate: `${x}px 0`, scale: `${scale}` } : {})
                    .on('pointerenter', Msg.SelectedKey({ key, source: 'pointer' }))
                    .on('click', Msg.CommittedKey({ key, reason: 'click' }))
                    .children(
                        model.mode === 'overlay'
                            ? Option.match(Record.get(model.thumbs, url), {
                                  onNone: () => h.div.class('shot-empty').attr('aria-hidden', 'true'),
                                  onSome: (blob) => h.div.class('shot').children(BitmapCanvas(h, { key: `bmp-${key}`, props: { source: blob, subject: url, alt: DECORATIVE_ALT } })),
                              })
                            : undefined,
                        meta.audible || meta.muted
                            ? h.span
                                  .class('badge-audio')
                                  .attrs({ 'aria-label': msg(meta.muted ? 'muted' : 'audible') })
                                  .children(h.span.class(`glyph-mask ${meta.muted ? 'muted-glyph' : 'audio-glyph'}`).attr('aria-hidden', 'true'))
                            : undefined,
                        h.div
                            .class('scrim')
                            .children(
                                h.div.class('scrim-blur').attr('aria-hidden', 'true'),
                                h.div.class('scrim-tint').attr('aria-hidden', 'true'),
                                h.div
                                    .class('scrim-row')
                                    .children(
                                        h.span
                                            .class('scrim-icons')
                                            .children(
                                                meta.groupColor === undefined ? undefined : h.span.class('group-dot').attr('data-group', meta.groupColor),
                                                h.img.class('favicon').attrs({ src: browser.runtime.getURL(`/_favicon/?${new URLSearchParams({ pageUrl: url, size: '64' }).toString()}`), alt: '', width: '14', height: '14' }),
                                                meta.pinned ? h.span.class('glyph-mask pin-glyph inline-pin').attr('aria-label', msg('pinned')) : undefined,
                                                meta.asleep ? h.span.class('inline-asleep').attr('aria-label', msg('asleep')).children('☾') : undefined,
                                            ),
                                        h.div.class('scrim-text').children(h.span.class('card-title').children(highlight(meta.title, result.spans.title)), h.span.class('card-meta').children(highlight(meta.host, result.spans.host))),
                                    ),
                            ),
                    );
            };

            const telemetry = Option.match(activeResult, {
                onNone: () => [h.span.class('telemetry-count').children(`0/${results.length}`)],
                onSome: ({ entry }) =>
                    Rank.Entry.match(entry, {
                        Closed: ({ closed }) => [
                            h.span.class('telemetry-tag').children(msg('recently_closed')),
                            h.span.class('telemetry-sep').attr('aria-hidden', 'true').children('·'),
                            h.span.class('telemetry-host').children(closed.host),
                            h.span.class('telemetry-sep').attr('aria-hidden', 'true').children('·'),
                            h.span.class('telemetry-count').children(`${activeIndex + 1}/${results.length}`),
                        ],
                        Open: ({ tab, duplicateCount, otherWindow }) => [
                            ...(otherWindow ? [h.span.class('telemetry-tag').children('W2')] : []),
                            ...(duplicateCount > 1 ? [h.span.class('telemetry-tag').children(`×${duplicateCount}`)] : []),
                            ...(tab.splitViewId === Rank.SPLIT_VIEW_ID_NONE ? [] : [h.span.class('telemetry-tag').children('◫')]),
                            ...(tab.groupTitle.length > 0 ? [h.span.class('telemetry-group').children(tab.groupColor === undefined ? undefined : h.span.class('group-dot').attr('data-group', tab.groupColor), tab.groupTitle), h.span.class('telemetry-sep').attr('aria-hidden', 'true').children('·')] : []),
                            ...(tab.host.length > 0 ? [h.span.class('telemetry-host').children(tab.host), h.span.class('telemetry-sep').attr('aria-hidden', 'true').children('·')] : []),
                            h.span.class('telemetry-count').children(`${activeIndex + 1}/${results.length}`),
                        ],
                    }),
            });

            return h.div
                .class('monolith')
                .attrs({ 'data-mode': model.mode, 'data-latched': `${isLatched}`, 'data-ready': `${model.ready}`, 'data-actions-open': model.actionsOpen ? 'true' : undefined })
                .onMount(ObserveMonolith({}))
                .on('pointermove', ({ x, y }) => Msg.PointerMoved({ x, y }))
                .children(
                    h.div.class('strip-wrap').children(
                        model.mode === 'overlay' ? overflowChip({ edge: 'prev', count: model.windowRange.beforeCount, direction: -1, label: msg('previous_tabs') }) : undefined,
                        h.div
                            .class('cards')
                            .attrs({ id: 'cards', role: 'listbox', 'aria-orientation': model.mode === 'overlay' ? 'horizontal' : 'vertical', 'aria-label': msg('cards') })
                            .children(Array.match(visible, { onEmpty: () => h.p.class('empty').children(msg('none')), onNonEmpty: (items) => items.map(renderCard) })),
                        ...(model.mode === 'overlay'
                            ? bridges.map(({ splitViewId, centerX, width }) =>
                                  h.div
                                      .key(`bridge-${splitViewId}`)
                                      .class('split-bridge')
                                      .attr('aria-hidden', 'true')
                                      .style({ inlineSize: `${width}px`, translate: `${centerX}px 0` }),
                              )
                            : []),
                        model.mode === 'overlay' ? overflowChip({ edge: 'next', count: model.windowRange.afterCount, direction: 1, label: msg('next_tabs') }) : undefined,
                    ),
                    h.div
                        .class('divider-wrap')
                        .attr('aria-hidden', 'true')
                        .children(model.mode === 'overlay' ? h.div.class('specular-sweep').style({ '--hero-x': `${placed.heroX}px` }) : undefined),
                    h.search.class('search-bar').children(
                        h.span.class('glyph-mask search-icon').attr('aria-hidden', 'true'),
                        h.div.class('query-wrap').children(
                            h.input
                                .ref(QueryInputRef)
                                .class('query-input')
                                .attrs({
                                    type: 'text',
                                    role: 'combobox',
                                    'aria-label': msg('query'),
                                    'aria-controls': 'cards',
                                    'aria-expanded': 'true',
                                    'aria-autocomplete': 'list',
                                    'aria-activedescendant': activeId,
                                    autocomplete: 'off',
                                    spellcheck: 'false',
                                    placeholder: msg('search_placeholder'),
                                })
                                .value(model.query)
                                .on('input', ({ value }) => Msg.QueryEdited({ query: value }))
                                .on('pointerdown', Msg.LatchedNow()),
                            h.span.class('query-mirror').attr('aria-hidden', 'true').children(h.span.class('query-mirror-text').children(model.query), h.span.class('breath-caret')),
                        ),
                        h.div.class('telemetry').children(
                            ...telemetry,
                            h.button
                                .class('kbd-chip')
                                .attrs({ type: 'button', 'aria-label': msg('actions'), 'aria-expanded': `${model.actionsOpen}` })
                                .on('click', Msg.ToggledActions())
                                .children('⌘K'),
                        ),
                    ),
                    model.actionsOpen
                        ? ActionCombobox(h, {
                              key: 'actions-combobox',
                              props: { inline: true, open: true, autoHighlight: true, inputValue: model.actionsQuery, value: null, items: actionItems },
                              onEmit: {
                                  RequestedOpen: () => undefined,
                                  RequestedClose: () => Msg.ClosedActions(),
                                  RequestedInputValue: ({ inputValue }) => Msg.ActionsQueryEdited({ query: inputValue }),
                                  Picked: ({ value }) => (Predicate.isString(value) ? Msg.RanAction({ action: value }) : undefined),
                                  Highlighted: () => undefined,
                                  Settled: () => undefined,
                              },
                              view: (combobox) =>
                                  h.div.class('action-sheet').children(
                                      h.div.class('action-header').children(
                                          combobox.input(
                                              h.input
                                                  .ref(ActionInputRef)
                                                  .class('action-input')
                                                  .attrs({
                                                      type: 'text',
                                                      placeholder: msg('actions_placeholder'),
                                                      'aria-label': msg('actions'),
                                                      autocomplete: 'off',
                                                      spellcheck: 'false',
                                                  }),
                                          ),
                                      ),
                                      combobox.empty(h.div.class('action-empty')).children(msg('actions_empty')),
                                      combobox.list(h.div.class('action-list')).children(combobox.items.map(({ value, label }) => combobox.item({ element: h.div.class('action-item'), value }).children(h.span.class('action-label').children(label), h.kbd.class('action-kbd').children(ACTION_SHORTCUTS[value])))),
                                  ),
                          })
                        : undefined,
                );
        },
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Switcher = {
    run: ({ mode, key }: { readonly mode: typeof Message.Mode.Type; readonly key: string }): void => {
        document.title = msg('switcher');
        Object.assign(document.documentElement, { lang: browser.i18n.getUILanguage(), dir: browser.i18n.getMessage('@@bidi_dir') });
        document.documentElement.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
        const sheet = new CSSStyleSheet();
        Object.assign(document, { adoptedStyleSheets: [...document.adoptedStyleSheets, sheet] } satisfies Partial<Document>);
        const port = browser.runtime.connect({ name: mode === 'popup' ? Defaults.ports.popup : Defaults.ports.switcher });
        const incoming = Scripting.port(port, Message.ViewIn, { outgoing: Message.ViewOut }).pipe(
            Effect.map(({ messages, send }) =>
                send(Message.ViewOut.cases.Ready.make({ key, mode })).pipe(
                    Effect.ignoreCause,
                    Stream.fromEffect,
                    Stream.drain,
                    Stream.concat(
                        messages.pipe(
                            Stream.tap((value) => (Message.ViewIn.guards.Init(value) || Message.ViewIn.guards.Theme(value) ? Effect.sync(() => sheet.replaceSync(value.materialCss)) : Effect.void)),
                            Stream.catch(() => Stream.empty),
                        ),
                    ),
                ),
            ),
            Stream.unwrap,
        );
        const sink: PortSink = {
            send: (payload) => port.postMessage(payload),
            incoming,
            rtl: document.documentElement.matches(':dir(rtl)'),
        };
        const App = makeComponent(sink);
        const resolveKeyLayer = ResolveKey.toLayer(
            Effect.gen(function* () {
                const layout = yield* KeyboardSession.Layout;
                return ({ code }) => layout.character(code);
            }),
        ).pipe(Layer.provide(KeyboardSession.Layout.browser));
        Effect.runFork(BrowserHost.mount(App, { mode }, document.getElementById('root') ?? document.body, { head: false }).pipe(Layer.provide(resolveKeyLayer), Layer.launch, Effect.ignoreCause({ log: 'Warn' })));
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Switcher };
