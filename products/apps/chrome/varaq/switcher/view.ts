import { Query } from '@rasm/search/query';
import { Scripting } from '@rasm/web-extension/scripting';
import { Alt } from '@rasm/web-media/view/alt';
import { BitmapCanvas } from '@rasm/web-media/view/bitmap-canvas';
import { FocusStrip } from '@rasm/web-ui/collection/focus-strip';
import { KeyboardSession } from '@rasm/web-ui/interaction/keyboard-session';
import { Array, Context, Deferred, Duration, Effect, Function, Layer, Number, Option, Predicate, Queue, Record, Result, Schema, Stream } from 'effect';
import { Command, Component, Mount, Subscription, UiSchema } from 'effect/ui';
import { BrowserHost, Html, HtmlCommand, HtmlKeyboard, HtmlSubscription } from 'effect/ui/html';
import { makeCombobox } from 'effect/ui/kit';
import type messages from '#/_locales/en/messages.json';
import { Defaults } from '#/defaults';
import { Message } from '#/message';
import { Rank } from '#/rank';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STRIP = { heroWidth: 224, neighborScale: 0.825, heroGap: 14, outerGap: 10, coupledGap: 4, defaultWidth: 1040, popupSlots: 200 } as const;
const SESSION_OPTIONS = KeyboardSession.Options.make({ armDelay: Duration.millis(Defaults.armDelayMs) });
const DECORATIVE_ALT = Alt.cases.Decorative.make({});
const PRINTABLE = /^[\p{L}\p{Nd}/:.\-_]$/u;
const BARE_MODIFIERS = new Set(['Alt', 'Control', 'Meta', 'Shift']);
const INPUT_BASE = { type: 'text', autocomplete: 'off', spellcheck: 'false' } as const;
const HIDDEN = { 'aria-hidden': 'true' } as const;
const QueryInputRef = Html.ref('VaraqQuery', 'input');
const ActionInputRef = Html.ref('VaraqActions', 'input');
const CardRef = Html.ref('VaraqCard', 'div');

// --- [MODELS] --------------------------------------------------------------------------

const ActionId = Schema.Literals(['switch', 'restore', 'split', 'unsplit', 'mute', 'pin', 'duplicate', 'freeze', 'copy', 'close']);
const ACTION_SHORTCUTS = { switch: '⏎', restore: '⏎', split: '⌥⏎', unsplit: '⌥⏎', mute: '^M', pin: '^P', duplicate: '^D', freeze: '^S', copy: '⌘C', close: '^W' } as const satisfies Record<typeof ActionId.Type, string>;
const ActionCombobox = makeCombobox({ value: ActionId });

const Model = Schema.Struct({
    mode: Message.Mode,
    ready: Schema.Boolean,
    hostTabId: Schema.Int,
    hostWindowId: Schema.Int,
    tabs: Schema.Array(Rank.Tab),
    closed: Schema.Array(Rank.Closed),
    session: KeyboardSession.State,
    query: Schema.String,
    strip: FocusStrip.State,
    stripWidth: Schema.Finite,
    actions: Schema.Option(Schema.String),
    thumbs: Schema.Record(Schema.String, Schema.instanceOf(Blob)),
});

const Msg = UiSchema.TaggedEnum({
    Incoming: { event: Message.ViewIn },
    Painted: {},
    Measured: { width: Schema.Finite },
    Stepped: { by: Schema.Int, kind: Schema.Literals(['keep', 'external', 'unlatch']) },
    StripAction: { action: FocusStrip.Action },
    Jumped: { ordinal: Schema.Int },
    SessionEvent: { event: KeyboardSession.Event },
    QueryEdited: { query: Schema.String },
    TypedChar: { char: Schema.String },
    ResolveKey: { code: Schema.String },
    Committed: { key: Schema.Option(Schema.String), reason: Schema.Literals(['enter', 'click']) },
    Cancelled: { reason: Schema.Literals(['escape', 'blur']) },
    FocusedWindow: {},
    ActionsChanged: { query: Schema.Option(Schema.String) },
    ToggleSplit: {},
    RanAction: { action: ActionId },
});

// --- [SERVICES] ------------------------------------------------------------------------

class VaraqPort extends Context.Service<VaraqPort, { readonly incoming: Stream.Stream<typeof Message.ViewIn.Type>; readonly send: (payload: typeof Message.ViewOut.Type) => Effect.Effect<void>; readonly closed: Deferred.Deferred<void> }>()('@rasm/varaq/switcher/view/VaraqPort') {}
class SendOut extends Command.Service<SendOut>()('Varaq.sendOut', { args: { payload: Message.ViewOut } }) {}
class ResolveKey extends Command.Service<ResolveKey>()('Varaq.resolveKey', { args: { code: Schema.String }, success: Schema.Option(Schema.String) }) {}

const closeSelf = Command.make('Varaq.closeSelf', { args: {} }, () => Effect.sync(() => globalThis.close()).pipe(Effect.as(Component.noop)));
const copyUrl = Command.make('Varaq.copyUrl', { args: { url: Schema.String } }, ({ url }) => Effect.tryPromise({ try: () => navigator.clipboard.writeText(url), catch: Function.constVoid }).pipe(Effect.ignore, Effect.as(Component.noop)));
const focusQuery = HtmlCommand.focus(QueryInputRef, () => Component.noop);
const focusActions = HtmlCommand.focus(ActionInputRef, () => Component.noop);

const ObserveMonolith = Mount.makeStream('VaraqMonolithObserver', { args: { mode: Message.Mode } }, (node: HTMLDivElement, { mode }) =>
    Stream.unwrap(
        VaraqPort.use((port) =>
            Effect.succeed(
                Stream.callback<{ readonly inline: number; readonly block: number }>((q) => {
                    const obs = new ResizeObserver((entries) => {
                        const box = entries[0]?.borderBoxSize[0];
                        Queue.offerUnsafe(q, { inline: Math.round(box?.inlineSize ?? node.getBoundingClientRect().width), block: Math.ceil(box?.blockSize ?? node.getBoundingClientRect().height) });
                    });
                    return Effect.acquireRelease(
                        Effect.sync(() => obs.observe(node)),
                        () => Effect.sync(() => obs.disconnect()),
                    );
                }).pipe(
                    Stream.interruptWhen(Deferred.await(port.closed)),
                    Stream.tap(({ block }) => (mode === 'overlay' && block > 0 ? port.send(Message.ViewOut.cases.Resize.make({ panelBlock: block })) : Effect.void)),
                    Stream.filterMap(({ inline }) => (inline > 0 ? Result.succeed(Msg.Measured({ width: inline })) : Result.failVoid)),
                ),
            ),
        ),
    ),
);

const PortSubscription = Subscription.make('varaq-port', Stream.unwrap(VaraqPort.use(({ incoming }) => Effect.succeed(incoming.pipe(Stream.map((event) => Msg.Incoming({ event })))))));

// --- [OPERATIONS] ----------------------------------------------------------------------

const indexCache = new WeakMap<readonly (typeof Rank.Tab.Type)[], { readonly closed: readonly (typeof Rank.Closed.Type)[]; readonly hostWindowId: number; readonly index: ReturnType<typeof Rank.index> }>();

const searchModel = (m: (typeof Model)['Type']) => {
    const hit = indexCache.get(m.tabs);
    const entry = hit !== undefined && hit.closed === m.closed && hit.hostWindowId === m.hostWindowId ? hit : { closed: m.closed, hostWindowId: m.hostWindowId, index: Rank.index({ open: m.tabs, closed: m.closed, hostWindowId: m.hostWindowId }) };
    indexCache.set(m.tabs, entry);
    return Rank.query(entry.index, m.query);
};

const msg = (key: keyof typeof messages): string => browser.i18n.getMessage(key);
const slotsFor = (mode: typeof Message.Mode.Type, w: number): number => (mode === 'popup' ? STRIP.popupSlots : FocusStrip.slotsFor({ availableWidth: w, heroWidth: STRIP.heroWidth, neighborScale: STRIP.neighborScale }));
const targetOf = Rank.Entry.match({ Open: ({ tab }) => Message.Target.cases.Tab.make({ tabId: tab.id, windowId: tab.windowId }), Closed: ({ closed }) => Message.Target.cases.Closed.make({ sessionId: closed.sessionId }) });
const splitIdOf = Rank.Entry.match({ Open: ({ tab }) => tab.splitViewId, Closed: () => Rank.SPLIT_VIEW_ID_NONE });
const isHeldState = KeyboardSession.State.isAnyOf(['Holding', 'Arming']);

const initialSession = (mode: typeof Message.Mode.Type, held: boolean, revealed: boolean): typeof KeyboardSession.State.Type => {
    if (mode === 'popup' || !held) {
        return KeyboardSession.State.cases.Latched.make({ query: '' });
    }
    return revealed ? KeyboardSession.State.cases.Holding.make({ revealedAt: 0 }) : KeyboardSession.State.cases.Arming.make({ startedAt: 0 });
};

const reduceStrip = (m: (typeof Model)['Type'], action: typeof FocusStrip.Action.Type, wrap = true) => FocusStrip.reduce(m.strip, action, { ids: searchModel(m).map(({ entry }) => Rank.entryKey(entry)), slots: slotsFor(m.mode, m.stripWidth), mode: 'spatial-anchor', rtl: false, wrap }).state;

const scrollIfPopup = (mode: typeof Message.Mode.Type, activeId: Option.Option<string>) => (mode === 'popup' ? Option.match(activeId, { onNone: () => [], onSome: (key) => [HtmlCommand.ScrollIntoView.make({ ref: CardRef.at(key), options: { block: 'nearest', inline: 'nearest' } }).pipe(Command.asNoop)] }) : []);

const ACTIONS_KEYS = HtmlKeyboard.shortcuts([
    { key: 'Escape', whileTyping: true, message: Msg.ActionsChanged({ query: Option.none() }) },
    { key: 'k', mod: true, whileTyping: true, message: Msg.ActionsChanged({ query: Option.none() }) },
]);

const BASE_KEYS = HtmlKeyboard.shortcuts([
    ...([false, true] as const).map((alt) => ({ key: 'Escape', ...(alt ? { alt } : {}), whileTyping: true, message: Msg.Cancelled({ reason: 'escape' }) })),
    { key: 'k', mod: true, whileTyping: true, message: Msg.ActionsChanged({ query: Option.some('') }) },
    { key: 'Enter', alt: true, whileTyping: true, message: Msg.ToggleSplit() },
    { key: 'Enter', whileTyping: true, message: Msg.Committed({ key: Option.none(), reason: 'enter' }) },
    ...([false, true] as const).flatMap((alt) => ([false, true] as const).map((shift) => ({ key: 'Tab', ...(alt ? { alt } : {}), shift, whileTyping: true, repeat: true, message: Msg.Stepped({ by: shift ? -1 : 1, kind: alt ? 'unlatch' : 'keep' }) }))),
    ...(['ArrowDown', 'ArrowUp'] as const).flatMap((key) => [false, true].map((alt) => ({ key, ...(alt ? { alt } : {}), whileTyping: true, repeat: true, message: Msg.Stepped({ by: key === 'ArrowDown' ? 1 : -1, kind: 'keep' }) }))),
    ...Record.collect({ m: 'mute', p: 'pin', d: 'duplicate', s: 'freeze', w: 'close' } as const, (key, action) => ({ key, ctrl: true, whileTyping: true, message: Msg.RanAction({ action }) })),
    ...Array.range(1, 9).map((ordinal) => ({ key: `${ordinal}`, mod: true, whileTyping: true, message: Msg.Jumped({ ordinal }) })),
    { key: 'Backspace', meta: true, whileTyping: true, message: Msg.RanAction({ action: 'close' }) },
]);

const STEP_SESSION = {
    keep: (session: typeof KeyboardSession.State.Type) => session,
    unlatch: () => KeyboardSession.State.cases.Holding.make({ revealedAt: 0 }),
    external: (session: typeof KeyboardSession.State.Type) => KeyboardSession.transition(session, KeyboardSession.Event.cases.Invoked.make({ at: 0 }), SESSION_OPTIONS).state,
} as const;

const buildActionItems = (model: (typeof Model)['Type'], entry: typeof Rank.Entry.Type) => {
    const act = (value: typeof ActionId.Type, labelKey: keyof typeof messages) => ({ value, label: msg(labelKey) });
    return Rank.Entry.match(entry, {
        Closed: () => [act('restore', 'action_restore'), act('copy', 'action_copy_url')],
        Open: ({ tab }) => {
            const splittable = Array.findFirst(model.tabs, ({ id }) => id === model.hostTabId).pipe(Option.exists((h) => h.id !== tab.id && h.windowId === tab.windowId && h.pinned === tab.pinned && h.groupId === tab.groupId && h.splitViewId === Rank.SPLIT_VIEW_ID_NONE && tab.splitViewId === Rank.SPLIT_VIEW_ID_NONE));
            return [
                act('switch', 'action_switch'),
                ...(tab.splitViewId === Rank.SPLIT_VIEW_ID_NONE ? [] : [act('unsplit', 'action_unsplit')]),
                ...(tab.splitViewId === Rank.SPLIT_VIEW_ID_NONE && splittable ? [act('split', 'action_split')] : []),
                act('mute', tab.muted ? 'action_unmute' : 'action_mute'),
                act('pin', tab.pinned ? 'action_unpin' : 'action_pin'),
                act('duplicate', 'action_duplicate'),
                ...(tab.active || tab.asleep ? [] : [act('freeze', 'action_sleep')]),
                act('copy', 'action_copy_url'),
                act('close', 'action_close'),
            ];
        },
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const VaraqSwitcher = Html.component({ name: 'VaraqSwitcher', props: Schema.Struct({ mode: Message.Mode, rtl: Schema.Boolean }), model: Model, message: Msg }).make({
    init: ($) => ({
        mode: $.props.mode,
        ready: false,
        hostTabId: -1,
        hostWindowId: -1,
        tabs: [],
        closed: [],
        session: $.props.mode === 'popup' ? KeyboardSession.State.cases.Latched.make({ query: '' }) : KeyboardSession.initial,
        query: '',
        strip: FocusStrip.State.make({ activeId: Option.none(), previousIds: [], window: FocusStrip.window({ count: 0, active: 0, slots: 5, mode: 'spatial-anchor' }), pointer: { armed: false, last: Option.none() } }),
        stripWidth: STRIP.defaultWidth,
        actions: Option.none(),
        thumbs: {},
    }),
    subscriptions: ({ model, props }) => [
        PortSubscription,
        HtmlSubscription.onWindow('focus', Msg.FocusedWindow()),
        model.mode === 'overlay' && HtmlSubscription.onWindow('blur', Msg.Cancelled({ reason: 'blur' })),
        HtmlSubscription.onDocument(
            'keydown',
            (p) => {
                if (p.composing || Option.isSome(model.actions)) {
                    return p.composing ? undefined : ACTIONS_KEYS(p);
                }
                const held = isHeldState(model.session);
                const mod = p.meta || p.ctrl;
                const rules: readonly (readonly [boolean, () => typeof Msg.Type])[] = [
                    [(p.key === 'ArrowRight' || p.key === 'ArrowLeft') && !mod && (model.query === '' || held), () => Msg.Stepped({ by: (p.key === 'ArrowRight' ? 1 : -1) * (props.rtl ? -1 : 1), kind: 'keep' })],
                    [held && (p.key === 'Backspace' || p.key === 'Delete'), () => Msg.RanAction({ action: 'close' })],
                    [p.meta && !p.ctrl && !p.alt && p.key.toLowerCase() === 'c' && model.query === '', () => Msg.RanAction({ action: 'copy' })],
                    [held && !mod && !BARE_MODIFIERS.has(p.key), () => Msg.ResolveKey({ code: p.code })],
                ];
                return (
                    BASE_KEYS(p) ??
                    Array.findFirst(rules, ([ok]) => ok).pipe(
                        Option.map(([, make]) => make()),
                        Option.getOrUndefined,
                    )
                );
            },
            { capture: true, preventDefault: true },
        ),
        HtmlSubscription.onDocument('keyup', ({ alt, ctrl, meta }) => (KeyboardSession.modifiersHeld({ altKey: alt, ctrlKey: ctrl, metaKey: meta }) ? undefined : Msg.SessionEvent({ event: KeyboardSession.Event.cases.ModifierReleased.make({}) })), { capture: true }),
    ],
    update: ($, message) => {
        const closeCmd = $.model.mode === 'popup' ? [closeSelf.make({})] : [];
        const send = (payload: typeof Message.ViewOut.Type) => SendOut.make({ payload });
        const cancel = (reason: 'escape' | 'blur') => $.evolve({ session: KeyboardSession.State.cases.Cancelled.make({ reason }), actions: Option.none() }).run(send(Message.ViewOut.cases.Cancel.make({})), ...closeCmd);
        const findEntry = (key: Option.Option<string>) => key.pipe(Option.flatMap((wanted) => Array.findFirst(searchModel($.model), ({ entry }) => Rank.entryKey(entry) === wanted)));
        const commit = (key: Option.Option<string>, reason: 'enter' | 'click' | 'release') =>
            findEntry(key).pipe(Option.match({ onNone: () => cancel('escape'), onSome: ({ entry }) => $.evolve({ session: KeyboardSession.State.cases.Committed.make({ reason }) }).run(send(Message.ViewOut.cases.Commit.make({ target: targetOf(entry) })), ...closeCmd) }));
        const syncWith = (patch: Partial<(typeof Model)['Type']>, scroll: boolean) => {
            const next = { ...$.model, ...patch };
            const strip = reduceStrip(next, FocusStrip.Action.Synced({}));
            return $.set({ ...next, strip }).run(...(scroll ? scrollIfPopup($.model.mode, strip.activeId) : []));
        };
        const setQuery = (query: string, focus: boolean) => {
            const session = KeyboardSession.State.cases.Latched.make({ query });
            const next = { ...$.model, query, session };
            const strip = reduceStrip(next, FocusStrip.Action.Synced({ activeId: Option.getOrUndefined(Array.head(searchModel(next).map(({ entry }) => Rank.entryKey(entry)))) }));
            return $.evolve({ strip, query, session }).run(...(KeyboardSession.State.guards.Latched($.model.session) ? [] : [send(Message.ViewOut.cases.Latched.make({}))]), ...(focus ? [focusQuery] : []), ...scrollIfPopup($.model.mode, strip.activeId));
        };
        const closeActions = () => $.evolve({ actions: Option.none() });
        const runAction = (action: typeof ActionId.Type) => {
            const active = findEntry($.model.strip.activeId);
            if (Option.isNone(active)) {
                return closeActions();
            }
            const { entry } = active.value;
            if (action === 'switch' || action === 'restore') {
                return commit($.model.strip.activeId, 'enter');
            }
            if (action === 'copy') {
                return closeActions().run(copyUrl.make({ url: Rank.Entry.match(entry, { Open: ({ tab }) => tab.url, Closed: ({ closed }) => closed.url }) }), focusQuery);
            }
            return Rank.Entry.match(entry, { Closed: closeActions, Open: ({ tab }) => closeActions().run(send(Message.ViewOut.cases.Action.make({ kind: action, tabId: tab.id })), focusQuery) });
        };
        const step = (by: number, kind: 'keep' | 'external' | 'unlatch') => {
            const strip = reduceStrip($.model, FocusStrip.Action.Stepped({ delta: by }));
            const unlatch = kind === 'unlatch' && KeyboardSession.State.guards.Latched($.model.session) ? [send(Message.ViewOut.cases.Unlatched.make({}))] : [];
            return $.evolve({ strip, session: STEP_SESSION[kind]($.model.session) }).run(...unlatch, ...scrollIfPopup($.model.mode, strip.activeId));
        };
        const applySession = (event: typeof KeyboardSession.Event.Type) => {
            const next = KeyboardSession.transition($.model.session, event, SESSION_OPTIONS).state;
            return KeyboardSession.State.guards.Committed(next) ? commit($.model.strip.activeId, 'release') : $.evolve({ session: next });
        };
        return Msg.match(message, {
            Incoming: ({ event }) =>
                Message.ViewIn.match(event, {
                    Init: ({ hostTabId, hostWindowId, by, held, revealed, tabs, closed }) => {
                        const base = { ...$.model, hostTabId, hostWindowId, tabs, closed, session: initialSession($.model.mode, held, revealed), query: '', ready: false };
                        const keys = searchModel(base).map(({ entry }) => Rank.entryKey(entry));
                        const activeId = Array.match(keys, { onEmpty: () => undefined, onNonEmpty: (p) => p[(((by > 0 && tabs[0]?.id !== hostTabId ? by - 1 : by) % p.length) + p.length) % p.length] });
                        const strip = reduceStrip(base, FocusStrip.Action.Synced({ activeId }));
                        return $.set({ ...base, strip }).run(
                            HtmlCommand.waitForPaint(() => Msg.Painted()),
                            focusQuery,
                            ...scrollIfPopup($.model.mode, strip.activeId),
                        );
                    },
                    Step: ({ by }) => step(by, 'external'),
                    Reveal: () => applySession(KeyboardSession.Event.cases.ArmElapsed.make({ at: Defaults.armDelayMs })),
                    Released: () => applySession(KeyboardSession.Event.cases.ModifierReleased.make({})),
                    Theme: () => $.model,
                    Updated: ({ tabs, closed }) => syncWith({ tabs, closed }, true),
                    Thumb: ({ url, blob }) => $.evolve({ thumbs: { ...$.model.thumbs, [url]: blob } }),
                    Close: () => ($.model.mode === 'popup' ? $.run(closeSelf.make({})) : $.model),
                }),
            Painted: () => $.evolve({ ready: true }),
            Measured: ({ width }) => syncWith({ stripWidth: width }, false),
            Stepped: ({ by, kind }) => step(by, kind),
            StripAction: ({ action }) => {
                const strip = reduceStrip($.model, action, false);
                return $.evolve({ strip }).run(...scrollIfPopup($.model.mode, strip.activeId));
            },
            Jumped: ({ ordinal }) => Option.match(Array.get(searchModel($.model), ordinal - 1), { onNone: () => $.model, onSome: ({ entry }) => commit(Option.some(Rank.entryKey(entry)), 'enter') }),
            SessionEvent: ({ event }) => applySession(event),
            QueryEdited: ({ query }) => setQuery(query, false),
            TypedChar: ({ char }) => setQuery(`${$.model.query}${char}`, true),
            ResolveKey: ({ code }) => $.run(Command.map(ResolveKey.make({ code }), Option.match({ onNone: () => Component.noop, onSome: (char) => (PRINTABLE.test(char) ? Msg.TypedChar({ char }) : Component.noop) }))),
            Committed: ({ key, reason }) => commit(key.pipe(Option.orElse(() => $.model.strip.activeId)), reason),
            Cancelled: ({ reason }) => cancel(reason),
            FocusedWindow: () => $.run(Option.isSome($.model.actions) ? focusActions : focusQuery),
            ActionsChanged: ({ query }) => $.evolve({ actions: query }).run(...(Option.isSome(query) === Option.isSome($.model.actions) ? [] : [Option.isSome(query) ? focusActions : focusQuery])),
            ToggleSplit: () => findEntry($.model.strip.activeId).pipe(Option.match({ onNone: () => $.model, onSome: ({ entry }) => Rank.Entry.match(entry, { Closed: () => $.model, Open: ({ tab }) => runAction(tab.splitViewId === Rank.SPLIT_VIEW_ID_NONE ? 'split' : 'unsplit') }) })),
            RanAction: ({ action }) => runAction(action),
        });
    },
    view: (h, model) => {
        const { rtl } = h.props;
        const overlay = model.mode === 'overlay';
        const actionsOpen = Option.isSome(model.actions);
        const results = searchModel(model);
        const keyOf = ({ entry }: (typeof results)[number]) => Rank.entryKey(entry);
        const activeIndex = Option.flatMap(model.strip.activeId, (k) => Array.findFirstIndex(results, (r) => keyOf(r) === k)).pipe(Option.getOrElse(() => 0));
        const activeResult = Array.get(results, activeIndex);
        const splitAt = (i: number) => Option.match(Array.get(results, i), { onNone: () => Rank.SPLIT_VIEW_ID_NONE, onSome: ({ entry }) => splitIdOf(entry) });
        const placed = FocusStrip.place(FocusStrip.Layout.make({ ...STRIP, mode: 'spatial-anchor', slots: slotsFor(model.mode, model.stripWidth) }), { count: results.length, active: activeIndex, window: model.strip.window, rtl, coupled: (l, r) => splitAt(l) !== Rank.SPLIT_VIEW_ID_NONE && splitAt(l) === splitAt(r) });
        const visible = Array.filterMap(placed.items, (item) => Option.match(Array.get(results, item.index), { onNone: () => Result.failVoid, onSome: (result) => Result.succeed({ ...item, result }) }));
        const hi = (text: string, spans: readonly (readonly [number, number])[]) => Query.segments(text, spans).map(({ text: part, matched }, i) => (matched ? h.mark.key(`${i}`).class('match').children(part) : part));
        const tag = (text: string) => h.span.class('telemetry-tag').children(text);
        const hidden = (cls: string) => h.div.attrs({ class: cls, ...HIDDEN });
        const glyph = (cls: string, label?: string) => h.span.attrs({ class: `glyph-mask ${cls}`, ...(label === undefined ? HIDDEN : { 'aria-label': label }) });
        const sep = h.span.attrs({ class: 'telemetry-sep', ...HIDDEN }).children('·');
        const chip = (edge: 'prev' | 'next', count: number, direction: -1 | 1) =>
            h.button
                .attrs({ class: `overflow-chip ${edge}`, type: 'button', 'aria-label': msg(edge === 'prev' ? 'previous_tabs' : 'next_tabs'), 'aria-hidden': count === 0 ? 'true' : undefined, tabindex: count === 0 ? '-1' : '0' })
                .disabled(count === 0)
                .on('click', Msg.StripAction({ action: FocusStrip.Action.Paged({ direction }) }))
                .children(h.span.children((edge === 'prev') === rtl ? `${count} ›` : `‹ ${count}`));
        const cards = visible.map(({ result, x, scale, active }) => {
            const key = keyOf(result);
            const meta = Rank.Entry.match(result.entry, { Closed: ({ closed }) => ({ ...closed, pinned: false, audible: false, muted: false, asleep: false, groupColor: undefined }), Open: ({ tab }) => tab });
            const icons = h.span
                .class('scrim-icons')
                .children(
                    meta.groupColor === undefined ? undefined : h.span.attrs({ class: 'group-dot', 'data-group': meta.groupColor }),
                    h.img.attrs({ class: 'favicon', src: browser.runtime.getURL(`/_favicon/?${new URLSearchParams({ pageUrl: meta.url, size: '64' }).toString()}`), alt: '', width: '13', height: '13' }),
                    meta.pinned && (active || !overlay) ? glyph('pin-glyph inline-pin', msg('pinned')) : undefined,
                    meta.asleep ? h.span.attrs({ class: 'inline-asleep', 'aria-label': msg('asleep') }).children('☾') : undefined,
                );
            const thumb = Option.match(Record.get(model.thumbs, meta.url), { onNone: () => hidden('shot'), onSome: (blob) => h.div.class('shot').children(BitmapCanvas(h, { key: `bmp-${key}`, props: { source: blob, subject: meta.url, alt: DECORATIVE_ALT } })) });
            const audio = meta.audible || meta.muted ? h.span.attrs({ class: 'badge-audio', 'aria-label': msg(meta.muted ? 'muted' : 'audible') }).children(glyph(meta.muted ? 'muted-glyph' : 'audio-glyph')) : undefined;
            const scrim = h.div.class('scrim').children(icons, h.div.class('scrim-text').children(h.span.class('card-title').children(hi(meta.title, result.spans.title)), h.span.class('card-meta').children(hi(meta.host, result.spans.host))));
            return h.div
                .key(key)
                .ref(CardRef.at(key))
                .attrs({ class: 'card', id: `card-${key}`, role: 'option', 'aria-selected': `${active}`, 'data-asleep': meta.asleep ? 'true' : undefined })
                .style(overlay ? { translate: `${x}px 0`, scale: `${scale}` } : {})
                .on('pointerenter', Msg.StripAction({ action: FocusStrip.Action.Selected({ id: key, source: 'pointer' }) }))
                .on('click', Msg.Committed({ key: Option.some(key), reason: 'click' }))
                .children(thumb, audio, scrim);
        });
        const telemetry = Option.match(activeResult, {
            onNone: () => [h.span.class('telemetry-count').children(`0/${results.length}`)],
            onSome: ({ entry }) =>
                Rank.Entry.match(entry, {
                    Closed: ({ closed }) => [tag(msg('recently_closed')), sep, h.span.class('telemetry-host').children(closed.host), sep, h.span.class('telemetry-count').children(`${activeIndex + 1}/${results.length}`)],
                    Open: ({ tab, duplicateCount, otherWindow }) => [
                        ...(otherWindow ? [tag('W2')] : []),
                        ...(duplicateCount > 1 ? [tag(`×${duplicateCount}`)] : []),
                        ...(tab.splitViewId === Rank.SPLIT_VIEW_ID_NONE ? [] : [tag('◫')]),
                        ...(tab.groupTitle.length > 0 ? [tab.groupColor === undefined ? undefined : h.span.attrs({ class: 'group-dot', 'data-group': tab.groupColor }), h.span.class('telemetry-group').children(tab.groupTitle), sep] : []),
                        ...(tab.host.length > 0 ? [h.span.class('telemetry-host').children(tab.host), sep] : []),
                        h.span.class('telemetry-count').children(`${activeIndex + 1}/${results.length}`),
                    ],
                }),
        });
        const bridges = (overlay ? placed.couplings : []).map(({ leftIndex, centerX, width }) =>
            h.div
                .key(`bridge-${leftIndex}`)
                .attrs({ class: 'split-bridge', ...HIDDEN })
                .style({ inlineSize: `${Number.max(0, width - 16)}px`, translate: `${centerX}px 0` }),
        );
        const queryInput = h.input
            .ref(QueryInputRef)
            .attrs({ ...INPUT_BASE, class: 'query-input', role: 'combobox', 'aria-controls': 'cards', 'aria-expanded': 'true', 'aria-autocomplete': 'list' })
            .attrs({ 'aria-label': msg('query'), 'aria-activedescendant': Option.match(model.strip.activeId, { onNone: () => undefined, onSome: (key) => `card-${key}` }), placeholder: msg('search_placeholder') })
            .value(model.query)
            .on('input', ({ value }) => Msg.QueryEdited({ query: value }))
            .on('pointerdown', Msg.QueryEdited({ query: model.query }));
        const actionBtn = h.button
            .attrs({ class: 'kbd-chip', type: 'button', 'aria-label': msg('actions'), 'aria-expanded': `${actionsOpen}` })
            .on('click', Msg.ActionsChanged({ query: actionsOpen ? Option.none() : Option.some('') }))
            .children('⌘K');
        const sheet = Option.match(model.actions, {
            onNone: () => undefined,
            onSome: (inputValue) =>
                ActionCombobox(h, {
                    key: 'actions-combobox',
                    props: { inline: true, open: true, autoHighlight: true, inputValue, value: null, items: Option.match(activeResult, { onNone: Array.empty, onSome: ({ entry }) => buildActionItems(model, entry) }) },
                    onEmit: {
                        RequestedOpen: Function.constUndefined,
                        RequestedClose: () => Msg.ActionsChanged({ query: Option.none() }),
                        RequestedInputValue: ({ inputValue: q }) => Msg.ActionsChanged({ query: Option.some(q) }),
                        Picked: ({ value }) => (Predicate.isString(value) ? Msg.RanAction({ action: value }) : undefined),
                        Highlighted: Function.constUndefined,
                        Settled: Function.constUndefined,
                    },
                    view: (cb) =>
                        h.div
                            .class('action-sheet')
                            .children(
                                cb.input(h.input.ref(ActionInputRef).attrs({ ...INPUT_BASE, class: 'action-input', placeholder: msg('actions_placeholder'), 'aria-label': msg('actions') })),
                                cb.empty(h.div.class('action-empty')).children(msg('actions_empty')),
                                cb.list(h.div.class('action-list')).children(cb.items.map(({ value, label }) => cb.item({ element: h.div.class('action-item'), value }).children(h.span.class('action-label').children(label), h.kbd.class('action-kbd').children(ACTION_SHORTCUTS[value])))),
                            ),
                }),
        });
        const list = h.div.attrs({ class: 'cards', id: 'cards', role: 'listbox', 'aria-orientation': overlay ? 'horizontal' : 'vertical', 'aria-label': msg('cards') }).children(cards.length === 0 ? h.p.class('empty').children(msg('none')) : cards);
        const strip = h.div.class('strip-wrap').children(overlay ? chip('prev', model.strip.window.beforeCount, -1) : undefined, list, ...bridges, overlay ? chip('next', model.strip.window.afterCount, 1) : undefined);
        const searchBar = h.search.class('search-bar').children(overlay ? hidden('specular-sweep').style({ '--hero-x': `${placed.heroX}px` }) : undefined, glyph('search-icon'), queryInput, h.div.class('telemetry').children(...telemetry, actionBtn));
        return h.div
            .attrs({ class: 'monolith', 'data-mode': model.mode, 'data-latched': `${KeyboardSession.State.guards.Latched(model.session)}`, 'data-ready': `${model.ready}`, 'data-actions-open': actionsOpen ? 'true' : undefined })
            .onMount(ObserveMonolith({ mode: model.mode }))
            .on('pointermove', ({ x, y }) => Msg.StripAction({ action: FocusStrip.Action.PointerMoved({ x, y }) }))
            .children(strip, searchBar, sheet);
    },
});

const Switcher = {
    run: ({ mode, key }: { readonly mode: typeof Message.Mode.Type; readonly key: string }): void => {
        document.title = msg('switcher');
        Object.assign(document.documentElement, { lang: browser.i18n.getUILanguage(), dir: browser.i18n.getMessage('@@bidi_dir') });
        document.documentElement.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
        const sheet = new CSSStyleSheet();
        Object.assign(document, { adoptedStyleSheets: [...document.adoptedStyleSheets, sheet] } satisfies Partial<Document>);
        const portLayer = Layer.effect(
            VaraqPort,
            Effect.gen(function* () {
                const closed = yield* Deferred.make<void>();
                const channel = yield* Scripting.port(browser.runtime.connect({ name: mode === 'popup' ? Defaults.ports.popup : Defaults.ports.switcher }), Message.ViewIn, { outgoing: Message.ViewOut });
                const send = (payload: typeof Message.ViewOut.Type): Effect.Effect<void> => Deferred.isDone(closed).pipe(Effect.flatMap((done) => (done ? Effect.void : Effect.ignoreCause(channel.send(payload)))));
                yield* send(Message.ViewOut.cases.Ready.make({ key, mode }));
                return {
                    incoming: channel.messages.pipe(
                        Stream.tap((v) => (Message.ViewIn.guards.Init(v) || Message.ViewIn.guards.Theme(v) ? Effect.sync(() => sheet.replaceSync(v.css)) : Effect.void)),
                        Stream.catch(() => Stream.empty),
                        Stream.ensuring(Deferred.succeed(closed, undefined)),
                    ),
                    send,
                    closed,
                };
            }),
        );
        const layers = Layer.mergeAll(
            SendOut.toLayer(VaraqPort.use(({ send }) => Effect.succeed(({ payload }) => send(payload)))).pipe(Layer.provideMerge(portLayer)),
            ResolveKey.toLayer(KeyboardSession.Layout.use(({ character }) => Effect.succeed(({ code }) => character(code)))).pipe(Layer.provide(KeyboardSession.Layout.browser)),
        );
        Effect.runFork(BrowserHost.mount(VaraqSwitcher, { mode, rtl: document.documentElement.matches(':dir(rtl)') }, document.getElementById('root') ?? document.body, { head: false }).pipe(Layer.provide(layers), Layer.launch, Effect.ignoreCause({ log: 'Warn' })));
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Switcher };
