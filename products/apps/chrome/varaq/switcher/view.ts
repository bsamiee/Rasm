import { Query } from '@rasm/search/query';
import { Scripting } from '@rasm/web-extension/scripting';
import { Alt } from '@rasm/web-media/view/alt';
import { BitmapCanvas } from '@rasm/web-media/view/bitmap-canvas';
import { FocusStrip } from '@rasm/web-ui/collection/focus-strip';
import { KeyboardSession } from '@rasm/web-ui/interaction/keyboard-session';
import { Resize } from '@rasm/web-ui/interaction/resize';
import { Array, Context, Deferred, Duration, Effect, Function, Layer, Match, Number, Option, Predicate, Record, Result, Schema, Stream } from 'effect';
import { Command, Component, Mount, Subscription, UiSchema } from 'effect/ui';
import { BrowserHost, Html, HtmlCommand, HtmlKeyboard, HtmlSubscription } from 'effect/ui/html';
import { makeCombobox } from 'effect/ui/kit';
import type messages from '#/_locales/en/messages.json';
import { Defaults } from '#/defaults';
import { Message } from '#/message';
import { Rank } from '#/rank';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STRIP = { heroWidth: 224, neighborScale: 0.825, heroGap: 14, outerGap: 10, coupledGap: 4, defaultWidth: 1040, padding: 32, popupSlots: 200, bounds: { minimum: 1, maximum: 5 } } as const;
const SESSION_OPTIONS = KeyboardSession.Options.make({ armDelay: Duration.millis(Defaults.armDelayMs) });
const DECORATIVE_ALT = Alt.cases.Decorative.make({});
const PRINTABLE = /^[\p{L}\p{Nd}\-.\/:_]$/v;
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
    focused: Schema.Boolean,
    hostTabId: Schema.Int,
    pool: Schema.Struct({ open: Schema.Array(Rank.Tab), closed: Schema.Array(Rank.Closed), hostWindowId: Schema.Int }),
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
    BlurredWindow: {},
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
                Resize.observe(node).pipe(
                    Stream.interruptWhen(Deferred.await(port.closed)),
                    Stream.tap(({ height }) => (mode === 'overlay' && Math.ceil(height) > 0 ? port.send(Message.ViewOut.cases.Resize.make({ panelBlock: Math.ceil(height) })) : Effect.void)),
                    Stream.filterMap(({ width }) => (Math.round(width) > 0 ? Result.succeed(Msg.Measured({ width: Math.round(width) })) : Result.failVoid)),
                ),
            ),
        ),
    ),
);

const PortSubscription = Subscription.make('varaq-port', Stream.unwrap(VaraqPort.use(({ incoming }) => Effect.succeed(incoming.pipe(Stream.map((event) => Msg.Incoming({ event })))))));

// --- [OPERATIONS] ----------------------------------------------------------------------

const indexOf = Function.memoize(Rank.index);
const searchModel = (m: (typeof Model)['Type']) => Rank.query(indexOf(m.pool), m.query);
const msg = (key: keyof typeof messages): string => browser.i18n.getMessage(key);
const slotsFor = (mode: typeof Message.Mode.Type, w: number): number => (mode === 'popup' ? STRIP.popupSlots : FocusStrip.slotsFor({ availableWidth: w, heroWidth: STRIP.heroWidth, neighborScale: STRIP.neighborScale, padding: STRIP.padding, gap: STRIP.outerGap, bounds: STRIP.bounds }));
const targetOf = Rank.Entry.match({ Open: ({ tab }) => Message.Target.cases.Tab.make({ tabId: tab.id, windowId: tab.windowId }), Closed: ({ closed }) => Message.Target.cases.Closed.make({ sessionId: closed.sessionId }) });
const splitIdOf = Rank.Entry.match({ Open: ({ tab }) => tab.splitViewId, Closed: () => Rank.SPLIT_VIEW_ID_NONE });
const urlOf = Rank.Entry.match({ Open: ({ tab }) => tab.url, Closed: ({ closed }) => closed.url });
const isHeldState = KeyboardSession.State.isAnyOf(['Holding', 'Arming']);
const stepSession = (state: typeof KeyboardSession.State.Type, event: typeof KeyboardSession.Event.Type): typeof KeyboardSession.State.Type => KeyboardSession.transition(state, event, SESSION_OPTIONS).state;

const initSession = Match.type<typeof Message.Phase.Type>().pipe(
    Match.literalsExhaustive({
        Arming: () => stepSession(KeyboardSession.initial, KeyboardSession.Event.cases.Invoked.make({ at: 0 })),
        Holding: () => stepSession(stepSession(KeyboardSession.initial, KeyboardSession.Event.cases.Invoked.make({ at: 0 })), KeyboardSession.Event.cases.ArmElapsed.make({ at: Defaults.armDelayMs })),
        Latched: () => stepSession(KeyboardSession.initial, KeyboardSession.Event.cases.LatchedExplicitly.make({})),
    }),
);

const reduceStrip = (m: (typeof Model)['Type'], action: typeof FocusStrip.Action.Type, wrap = true) => FocusStrip.reduce(m.strip, action, { ids: searchModel(m).map(({ entry }) => Rank.entryKey(entry)), slots: slotsFor(m.mode, m.stripWidth), mode: 'spatial-anchor', wrap });

const scrollIfPopup = (mode: typeof Message.Mode.Type, activeId: Option.Option<string>) => (mode === 'popup' ? Option.match(activeId, { onNone: () => [], onSome: (key) => [HtmlCommand.ScrollIntoView.make({ ref: CardRef.at(key), options: { block: 'nearest', inline: 'nearest' } }).pipe(Command.asNoop)] }) : []);

const ACTIONS_KEYS = HtmlKeyboard.shortcuts(
    ([false, true] as const).flatMap((alt) => [
        { key: 'Escape', alt, whileTyping: true, message: Msg.ActionsChanged({ query: Option.none() }) },
        { key: 'k', mod: true, alt, whileTyping: true, message: Msg.ActionsChanged({ query: Option.none() }) },
    ]),
);

const BASE_KEYS = HtmlKeyboard.shortcuts([
    ...([false, true] as const).flatMap((alt) => [
        { key: 'Escape', alt, whileTyping: true, message: Msg.Cancelled({ reason: 'escape' }) },
        { key: 'k', mod: true, alt, whileTyping: true, message: Msg.ActionsChanged({ query: Option.some('') }) },
        ...([false, true] as const).map((shift) => ({ key: 'Tab', alt, shift, whileTyping: true, repeat: true, message: Msg.Stepped({ by: shift ? -1 : 1, kind: alt ? 'unlatch' : 'keep' }) })),
        ...(['ArrowDown', 'ArrowUp'] as const).map((key) => ({ key, alt, whileTyping: true, repeat: true, message: Msg.Stepped({ by: key === 'ArrowDown' ? 1 : -1, kind: 'keep' }) })),
        ...Record.collect({ m: 'mute', p: 'pin', d: 'duplicate', s: 'freeze', w: 'close' } as const, (key, action) => ({ key, ctrl: true, alt, whileTyping: true, message: Msg.RanAction({ action }) })),
        ...Array.range(1, 9).map((ordinal) => ({ key: `${ordinal}`, mod: true, alt, whileTyping: true, message: Msg.Jumped({ ordinal }) })),
    ]),
    { key: 'Enter', alt: true, whileTyping: true, message: Msg.ToggleSplit() },
    { key: 'Enter', whileTyping: true, message: Msg.Committed({ key: Option.none(), reason: 'enter' }) },
    { key: 'Backspace', meta: true, whileTyping: true, message: Msg.RanAction({ action: 'close' }) },
]);

const isTabAction = Schema.is(Message.ActionKind);

// --- [COMPOSITION] ---------------------------------------------------------------------

const VaraqSwitcher = Html.component({ name: 'VaraqSwitcher', props: Schema.Struct({ mode: Message.Mode, rtl: Schema.Boolean }), model: Model, message: Msg }).make({
    init: ($) => ({
        mode: $.props.mode,
        ready: false,
        focused: false,
        hostTabId: -1,
        pool: { open: [], closed: [], hostWindowId: -1 },
        session: $.props.mode === 'popup' ? initSession('Latched') : KeyboardSession.initial,
        query: '',
        strip: FocusStrip.empty,
        stripWidth: STRIP.defaultWidth,
        actions: Option.none(),
        thumbs: {},
    }),
    subscriptions: ({ model, props }) => [
        PortSubscription,
        HtmlSubscription.onWindow('focus', Msg.FocusedWindow()),
        model.mode === 'overlay' && model.focused && !KeyboardSession.State.guards.Arming(model.session) && HtmlSubscription.onWindow('blur', Msg.BlurredWindow()),
        HtmlSubscription.onDocument(
            'keydown',
            (p) => {
                const held = isHeldState(model.session);
                const mod = p.meta || p.ctrl;
                return p.composing
                    ? undefined
                    : Option.match(model.actions, {
                          onSome: () => ACTIONS_KEYS(p),
                          onNone: () =>
                              BASE_KEYS(p) ??
                              Array.findFirst(
                                  [
                                      [(p.key === 'ArrowRight' || p.key === 'ArrowLeft') && !mod && (model.query === '' || held), () => Msg.Stepped({ by: (p.key === 'ArrowRight' ? 1 : -1) * (props.rtl ? -1 : 1), kind: 'keep' })],
                                      [held && (p.key === 'Backspace' || p.key === 'Delete'), () => Msg.RanAction({ action: 'close' })],
                                      [p.meta && !p.ctrl && !p.alt && p.key.toLowerCase() === 'c' && model.query === '', () => Msg.RanAction({ action: 'copy' })],
                                      [held && !mod && !BARE_MODIFIERS.has(p.key), () => Msg.ResolveKey({ code: p.code })],
                                  ] as const,
                                  ([ok]) => ok,
                              ).pipe(
                                  Option.map(([, make]) => make()),
                                  Option.getOrUndefined,
                              ),
                      });
            },
            { capture: true, preventDefault: true },
        ),
        HtmlSubscription.onDocument('keyup', ({ key, alt, ctrl, meta }) => (BARE_MODIFIERS.has(key) && !KeyboardSession.modifiersHeld({ altKey: alt, ctrlKey: ctrl, metaKey: meta }) ? Msg.SessionEvent({ event: KeyboardSession.Event.cases.ModifierReleased.make({}) }) : undefined), { capture: true }),
    ],
    update: ($, message) => {
        const closeCmd = $.model.mode === 'popup' ? [closeSelf.make({})] : [];
        const send = (payload: typeof Message.ViewOut.Type) => SendOut.make({ payload });
        const cancel = (reason: 'escape' | 'blur') => $.evolve({ session: stepSession($.model.session, reason === 'escape' ? KeyboardSession.Event.cases.Escaped.make({}) : KeyboardSession.Event.cases.Blurred.make({})), actions: Option.none() }).run(send(Message.ViewOut.cases.Cancel.make({})), ...closeCmd);
        const findEntry = (key: Option.Option<string>) => key.pipe(Option.flatMap((wanted) => Array.findFirst(searchModel($.model), ({ entry }) => Rank.entryKey(entry) === wanted)));
        const commitWith = (key: Option.Option<string>, nextSession: typeof KeyboardSession.State.Type) =>
            findEntry(key).pipe(Option.match({ onNone: () => cancel('escape'), onSome: ({ entry }) => $.evolve({ session: nextSession }).run(send(Message.ViewOut.cases.Commit.make({ target: targetOf(entry) })), ...closeCmd) }));
        const commit = (key: Option.Option<string>, reason: 'enter' | 'click') => commitWith(key, stepSession($.model.session, KeyboardSession.Event.cases.Committed.make({ reason })));
        const syncWith = (patch: Partial<(typeof Model)['Type']>, scroll: boolean, activeId = Option.none<string>()) => {
            const next = { ...$.model, ...patch };
            const strip = reduceStrip(next, FocusStrip.Action.Synced({ activeId: Option.getOrUndefined(activeId) }));
            return $.set({ ...next, strip }).run(...(scroll ? scrollIfPopup($.model.mode, strip.activeId) : []));
        };
        const setQuery = (query: string, focus: boolean) => {
            const latched = KeyboardSession.State.guards.Latched($.model.session) ? $.model.session : stepSession($.model.session, KeyboardSession.Event.cases.LatchedExplicitly.make({}));
            const session = stepSession(latched, KeyboardSession.Event.cases.QueryChanged.make({ query }));
            const next = { ...$.model, query, session };
            const strip = reduceStrip(next, FocusStrip.Action.Synced({ activeId: Option.getOrUndefined(Array.head(searchModel(next).map(({ entry }) => Rank.entryKey(entry)))) }));
            return $.evolve({ strip, query, session }).run(...(KeyboardSession.State.guards.Latched($.model.session) ? [] : [send(Message.ViewOut.cases.Latched.make({}))]), ...(focus ? [focusQuery] : []), ...scrollIfPopup($.model.mode, strip.activeId));
        };
        const closeActions = () => $.evolve({ actions: Option.none() });
        const runAction = (action: typeof ActionId.Type) =>
            $.model.strip.activeId.pipe(
                findEntry,
                Option.match({
                    onNone: closeActions,
                    onSome: ({ entry }) =>
                        isTabAction(action)
                            ? Rank.Entry.match(entry, { Closed: closeActions, Open: ({ tab }) => closeActions().run(send(Message.ViewOut.cases.Action.make({ kind: action, tabId: tab.id })), focusQuery) })
                            : { switch: () => commit($.model.strip.activeId, 'enter'), restore: () => commit($.model.strip.activeId, 'enter'), copy: () => closeActions().run(copyUrl.make({ url: urlOf(entry) }), focusQuery) }[action](),
                }),
            );
        const step = (by: number, kind: 'keep' | 'external' | 'unlatch') => {
            const strip = reduceStrip($.model, FocusStrip.Action.Stepped({ delta: by }));
            const unlatch = kind === 'unlatch' && $.model.mode === 'overlay' && KeyboardSession.State.guards.Latched($.model.session) ? [send(Message.ViewOut.cases.Unlatched.make({}))] : [];
            const session = kind === 'keep' || $.model.mode === 'popup' ? $.model.session : stepSession($.model.session, KeyboardSession.Event.cases.Invoked.make({ at: 0 }));
            return $.evolve({ strip, session }).run(...unlatch, ...scrollIfPopup($.model.mode, strip.activeId));
        };
        const applySession = (event: typeof KeyboardSession.Event.Type) => {
            const next = stepSession($.model.session, event);
            return KeyboardSession.State.guards.Committed(next) ? commitWith($.model.strip.activeId, next) : $.evolve({ session: next });
        };
        return Msg.match(message, {
            Incoming: ({ event }) =>
                Message.ViewIn.match(event, {
                    Init: ({ hostTabId, hostWindowId, by, phase, tabs, closed }) => {
                        const base = { ...$.model, hostTabId, pool: { open: tabs, closed, hostWindowId }, session: initSession($.model.mode === 'popup' ? 'Latched' : phase), query: '', ready: false };
                        const keys = searchModel(base).map(({ entry }) => Rank.entryKey(entry));
                        const activeId = Array.match(keys, { onEmpty: () => undefined, onNonEmpty: (p) => p[(((by > 0 && tabs[0]?.id !== hostTabId ? by - 1 : by) % p.length) + p.length) % p.length] });
                        const strip = reduceStrip(base, FocusStrip.Action.Synced({ activeId }));
                        const painted = HtmlCommand.waitForPaint(() => Msg.Painted());
                        return $.set({ ...base, strip }).run(painted, ...(phase === 'Arming' && $.model.mode === 'overlay' ? [] : [focusQuery]), ...scrollIfPopup($.model.mode, strip.activeId));
                    },
                    Step: ({ by }) => step(by, 'external'),
                    Reveal: () => (KeyboardSession.State.guards.Arming($.model.session) ? $.evolve({ session: stepSession($.model.session, KeyboardSession.Event.cases.ArmElapsed.make({ at: Defaults.armDelayMs })) }).run(focusQuery) : $.model),
                    Released: () => applySession(KeyboardSession.Event.cases.ModifierReleased.make({})),
                    Theme: () => $.model,
                    Updated: ({ tabs, closed, replaced }) =>
                        syncWith(
                            { pool: { ...$.model.pool, open: tabs, closed } },
                            true,
                            Option.flatMap($.model.strip.activeId, (key) => Rank.successor(key, replaced)),
                        ),
                    Thumb: ({ url, blob }) => $.evolve({ thumbs: { ...$.model.thumbs, [url]: blob } }),
                    Close: () => ($.model.mode === 'popup' ? $.run(closeSelf.make({})) : $.model),
                }),
            Painted: () => $.evolve({ ready: true }).run(...(KeyboardSession.State.guards.Arming($.model.session) ? [send(Message.ViewOut.cases.Painted.make({}))] : [])),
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
            BlurredWindow: () => $.evolve({ focused: false }).run(HtmlCommand.waitForPaint(() => Msg.Cancelled({ reason: 'blur' }))),
            Cancelled: ({ reason }) => (reason === 'blur' && $.model.focused ? $.model : cancel(reason)),
            FocusedWindow: () => $.evolve({ focused: true }).run(Option.match($.model.actions, { onNone: () => focusQuery, onSome: () => focusActions })),
            ActionsChanged: ({ query }) => {
                const opening = Option.isSome(query) && Option.isNone($.model.actions);
                const closing = Option.isNone(query) && Option.isSome($.model.actions);
                const latching = opening && !KeyboardSession.State.guards.Latched($.model.session);
                const session = latching ? stepSession($.model.session, KeyboardSession.Event.cases.LatchedExplicitly.make({})) : $.model.session;
                return $.evolve({ actions: query, session }).run(...(latching ? [send(Message.ViewOut.cases.Latched.make({}))] : []), ...(opening ? [focusActions] : []), ...(closing ? [focusQuery] : []));
            },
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
        const visible = Array.filterMap(placed.items, (item) => Result.fromOption(Array.get(results, item.index), Function.constVoid).pipe(Result.map((result) => ({ ...item, result }))));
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
            const meta = Rank.Entry.match(result.entry, { Closed: ({ closed: { title, url, host } }) => ({ title, url, host, pinned: false, audible: false, muted: false, asleep: false, groupColor: undefined }), Open: ({ tab }) => tab });
            const icons = h.span
                .class('scrim-icons')
                .children(
                    meta.groupColor === undefined ? undefined : h.span.attrs({ class: 'group-dot', 'data-group': meta.groupColor }),
                    meta.url.length === 0 ? undefined : h.img.attrs({ class: 'favicon', src: browser.runtime.getURL(`/_favicon/?${new URLSearchParams({ pageUrl: meta.url, size: '64' }).toString()}`), alt: '', width: '13', height: '13' }),
                    meta.pinned && (active || !overlay) ? glyph('pin-glyph inline-pin', msg('pinned')) : undefined,
                    meta.asleep ? glyph('asleep-glyph inline-asleep', msg('asleep')) : undefined,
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
                        ...(tab.splitViewId === Rank.SPLIT_VIEW_ID_NONE ? [] : [h.span.class('telemetry-tag').children(glyph('split-glyph', msg('split_view')))]),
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
            .attrs({ class: 'kbd-chip', type: 'button', 'aria-label': `${msg('actions')} ⌘K`, 'aria-expanded': `${actionsOpen}` })
            .on('click', Msg.ActionsChanged({ query: actionsOpen ? Option.none() : Option.some('') }))
            .children('⌘K');
        const sheet = Option.match(model.actions, {
            onNone: () => undefined,
            onSome: (inputValue) =>
                ActionCombobox(h, {
                    key: 'actions-combobox',
                    props: {
                        inline: true,
                        open: true,
                        autoHighlight: true,
                        inputValue,
                        value: null,
                        items: Option.match(activeResult, {
                            onNone: Array.empty,
                            onSome: ({ entry }) => {
                                const act = (value: typeof ActionId.Type, labelKey: keyof typeof messages) => ({ value, label: msg(labelKey) });
                                return Rank.Entry.match(entry, {
                                    Closed: () => [act('restore', 'action_restore'), act('copy', 'action_copy_url')],
                                    Open: ({ tab }) => {
                                        const split = tab.splitViewId !== Rank.SPLIT_VIEW_ID_NONE;
                                        const splittable =
                                            !split && Array.findFirst(model.pool.open, ({ id }) => id === model.hostTabId).pipe(Option.exists((host) => host.id !== tab.id && host.windowId === tab.windowId && host.pinned === tab.pinned && host.groupId === tab.groupId && host.splitViewId === Rank.SPLIT_VIEW_ID_NONE));
                                        return [
                                            act('switch', 'action_switch'),
                                            ...(split ? [act('unsplit', 'action_unsplit')] : []),
                                            ...(splittable ? [act('split', 'action_split')] : []),
                                            act('mute', tab.muted ? 'action_unmute' : 'action_mute'),
                                            act('pin', tab.pinned ? 'action_unpin' : 'action_pin'),
                                            act('duplicate', 'action_duplicate'),
                                            ...(tab.active || tab.asleep ? [] : [act('freeze', 'action_sleep')]),
                                            act('copy', 'action_copy_url'),
                                            act('close', 'action_close'),
                                        ];
                                    },
                                });
                            },
                        }),
                    },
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
        document.documentElement.lang = browser.i18n.getUILanguage();
        document.documentElement.dir = browser.i18n.getMessage('@@bidi_dir');
        document.documentElement.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
        const sheet = new CSSStyleSheet();
        document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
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
            ResolveKey.toLayer(
                Effect.map(
                    KeyboardSession.layout(),
                    ({ character }) =>
                        ({ code }) =>
                            character(code),
                ),
            ),
        );
        Effect.runFork(BrowserHost.mount(VaraqSwitcher, { mode, rtl: document.documentElement.matches(':dir(rtl)') }, document.getElementById('root') ?? document.body, { head: false }).pipe(Layer.provide(layers), Layer.launch, Effect.ignoreCause({ log: 'Warn' })));
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Switcher };
