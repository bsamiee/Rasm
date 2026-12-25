import { SearchMatcher } from '@rasm/search/matcher';
import { ExtensionError } from '@rasm/web-extension/errors';
import { listen } from '@rasm/web-extension/listen';
import { ExtensionPort } from '@rasm/web-extension/port';
import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { SwitcherSession } from '@rasm/web-interaction/keyboard/switcher-session';
import { Hover } from '@rasm/web-interaction/pointer/hover';
import { Alt } from '@rasm/web-media/view/alt';
import { BitmapCanvas } from '@rasm/web-media/view/bitmap-canvas';
import { CollectionHero } from '@rasm/web-ui/collections/hero';
import { formatForAria, formatForDisplay } from '@tanstack/hotkeys';
import { Array, Context, Deferred, Effect, Function, Layer, Number, Option, Predicate, Queue, Record, Ref, Schema, Sink, Stream, Struct } from 'effect';
import { Command, Component, Mount, Subscription, UiSchema } from 'effect/ui';
import { BrowserHost, Html, HtmlCommand, HtmlHead, HtmlKeyboard, HtmlMount, HtmlSubscription } from 'effect/ui/html';
import { makeCombobox } from 'effect/ui/kit';
import type messages from '#/_locales/en/messages.json';
import { Message } from '#/message';
import { RecentTabs } from '#/recent-tabs';
import { SwitcherEntry } from '#/switcher/entry';

// --- [VALUES] --------------------------------------------------------------------------

const STRIP = { width: 224, neighborScale: 0.825, gap: { hero: 14, neighbors: 10, pair: 4 }, margin: 0 } as const;
const STRIP_PADDING = 24;
const DECORATIVE_ALT = Alt.cases.Decorative.make({});
const INPUT_BASE = { type: 'text', autocomplete: 'off', spellcheck: 'false' } as const;
const HIDDEN = { 'aria-hidden': 'true' } as const;

const hotkeys = {
    open: 'Enter',
    split: 'Alt+Enter',
    unsplit: 'Alt+Enter',
    copy: 'Mod+C',
    mute: { default: 'Control+M', alternates: ['Control+Alt+M'] },
    pin: { default: 'Control+P', alternates: ['Control+Alt+P'] },
    duplicate: { default: 'Control+D', alternates: ['Control+Alt+D'] },
    discard: { default: 'Control+S', alternates: ['Control+Alt+S'] },
    close: { default: 'Control+Shift+Backspace', mac: 'Control+W', alternates: ['Control+W', 'Control+Alt+W', 'Control+Alt+Shift+Backspace'] },
} as const satisfies Record<typeof SwitcherEntry.Action.Type, unknown>;

const sheetHotkey = { default: 'Mod+K', alternates: ['Mod+Alt+K'] } as const;

const LABELS = { open: 'action_switch', split: 'action_split', unsplit: 'action_unsplit', mute: 'action_mute', pin: 'action_pin', duplicate: 'action_duplicate', discard: 'action_sleep', copy: 'action_copy_url', close: 'action_close' } as const satisfies Record<typeof SwitcherEntry.Action.Type, keyof typeof messages>;

const Query = Html.ref('Query', 'input');
const Actions = Html.ref('Actions', 'input');
const Card = Html.ref('Card', 'div');

// --- [TYPES] ---------------------------------------------------------------------------

const Opening = Schema.Struct({ mode: Schema.Literals(['overlay', 'popup']), ...Struct.Record(['incognito', 'rtl', 'held'], Schema.Boolean), css: Schema.String, width: Schema.Finite, hostTabId: Schema.Int, delta: Schema.Int, recent: RecentTabs, list: SwitcherEntry.List });

const Model = Schema.Struct({
    ...Struct.Record(['ready', 'focused', 'copyRefused'], Schema.Boolean),
    list: SwitcherEntry.List,
    session: SwitcherSession.State,
    query: Schema.String,
    activeKey: Schema.optional(Schema.String),
    startIndex: Schema.Int,
    stripWidth: Schema.Finite,
    actions: Schema.Option(Schema.String),
    previews: Schema.Record(Schema.String, Schema.NullOr(Schema.instanceOf(Blob))),
});

const Msg = UiSchema.TaggedEnum({
    Received: { message: Message.ToSwitcher },
    Listed: { list: SwitcherEntry.List },
    Replaced: { removed: Schema.Int, added: Schema.Int },
    CopyRefused: {},
    Painted: {},
    Measured: { width: Schema.Finite },
    Stepped: { delta: Schema.Int, invoked: Schema.Boolean },
    Paged: { direction: Schema.Literals([-1, 1]) },
    Pointed: { key: Schema.String },
    Released: {},
    Queried: { query: Schema.String },
    Typed: { text: Schema.String },
    Committed: { key: Schema.optionalKey(Schema.String) },
    Jumped: { ordinal: Schema.Int },
    Cancelled: { blurred: Schema.Boolean },
    Focused: {},
    Blurred: {},
    ActionsChanged: { query: Schema.Option(Schema.String) },
    ActionsToggled: {},
    Ran: { action: SwitcherEntry.Action },
    SplitToggled: {},
});

class SwitcherPort extends Context.Service<SwitcherPort, { readonly messages: Stream.Stream<typeof Message.ToSwitcher.Type>; readonly send: (message: typeof Message.FromSwitcher.Type) => Effect.Effect<void> }>()('@rasm/varaq/switcher/view/SwitcherPort') {}
class Send extends Command.Service<Send>()('SwitcherView.send', { args: { message: Message.FromSwitcher } }) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const localized = (key: keyof typeof messages, ...substitutions: readonly string[]): string => browser.i18n.getMessage(key, [...substitutions]);

// --- [COMMANDS]

const Perform = Command.make('SwitcherView.perform', { args: { entry: SwitcherEntry, action: SwitcherEntry.Action, host: Schema.optionalKey(SwitcherEntry) } }, ({ entry, action, host }) =>
    SwitcherEntry.perform(entry, action, host).pipe(
        Effect.as(Component.noop),
        Effect.tapCause((cause) => Effect.logWarning(cause)),
        Effect.orElseSucceed(() => (action === 'copy' ? Msg.CopyRefused() : Component.noop)),
    ),
);
const closeWindow = Command.make('SwitcherView.closeWindow', {}, () => Effect.sync(() => globalThis.close()).pipe(Effect.as(Component.noop))).make({});
const leaving = [Send.make({ message: Message.FromSwitcher.cases.Closed.make({}) }), closeWindow];
const focusQuery = HtmlCommand.focus(Query, () => Component.noop);
const focusActions = HtmlCommand.focus(Actions, () => Component.noop);
const reportPaint = HtmlCommand.waitForPaint(() => Msg.Painted());

// --- [SUBSCRIPTIONS]

const PanelSize = Mount.makeStream('PanelSize', {}, (node: HTMLDivElement) =>
    Stream.unwrap(
        SwitcherPort.useSync(({ send }) =>
            HtmlMount.size(node).pipe(
                Stream.filter(({ width, height }) => width > 0 && height > 0),
                Stream.tap(({ height }) => send(Message.FromSwitcher.cases.Resize.make({ blockSize: Math.ceil(height) }))),
                Stream.map(({ width }) => Msg.Measured({ width: Math.round(width) })),
            ),
        ),
    ),
);

const received = Subscription.make('received', Stream.unwrap(SwitcherPort.useSync(({ messages }) => Stream.map(messages, (message) => Msg.Received({ message })))));

const listed = (hostTabId: number, recent: RecentTabs) =>
    Subscription.make('listed', hostTabId, () =>
        Stream.unwrap(
            Effect.map(Ref.make(recent), (current) => {
                const replacements = Stream.callback<typeof RecentTabs.Change.cases.Replaced.Type>((queue) => listen(browser.tabs.onReplaced, (added, removed) => Queue.offer(queue, RecentTabs.Change.cases.Replaced.make({ added, removed })))).pipe(
                    Stream.tap((change) => Ref.update(current, (held) => held.record(change))),
                    Stream.map(({ added, removed }) => Msg.Replaced({ added, removed })),
                );
                const lists = SwitcherEntry.changes.pipe(
                    Stream.mapEffect(() => Effect.zipWith(SwitcherEntry.query, Ref.get(current), (read, held) => Msg.Listed({ list: SwitcherEntry.list(read, hostTabId, held) }))),
                    Stream.catchCause((cause) => cause.pipe(Effect.logWarning, Stream.fromEffect, Stream.drain)),
                );
                return Stream.merge(replacements, lists);
            }),
        ),
    );

const copied = (deps: string) =>
    Subscription.make('copied', deps, (url) =>
        Stream.callback<never>(() =>
            Effect.map(Effect.abortSignal, (signal) =>
                ['beforecopy', 'copy'].forEach((name) =>
                    document.addEventListener(
                        name,
                        (event) => {
                            const { activeElement } = document;
                            const selects = activeElement instanceof HTMLInputElement && activeElement.selectionStart !== activeElement.selectionEnd;
                            (selects ? undefined : event)?.preventDefault();
                            (selects || !(event instanceof ClipboardEvent) ? undefined : event.clipboardData)?.setData('text/plain', url);
                        },
                        { signal },
                    ),
                ),
            ),
        ),
    );

const pictured = (urls: readonly string[]) => Subscription.make('pictured', urls, () => Stream.drain(Stream.fromEffect(SwitcherPort.use(({ send }) => send(Message.FromSwitcher.cases.Previews.make({ urls }))))));

// --- [STRIP]

const layoutOf = ({ activeKey, startIndex, stripWidth }: Pick<typeof Model.Type, 'activeKey' | 'startIndex' | 'stripWidth'>, results: ReturnType<typeof SwitcherEntry.search>) => {
    const splitAt = (index: number) => results[index]?.item.tab?.splitViewId;
    const activeIndex = Number.max(
        0,
        results.findIndex(({ item }) => item.key === activeKey),
    );
    return { activeIndex, ...CollectionHero.computeLayout(STRIP, { count: results.length, activeIndex, availableSize: stripWidth - STRIP_PADDING, startIndex, isPair: (previous, next) => splitAt(previous) !== undefined && splitAt(previous) === splitAt(next) }) };
};

const reveal = (mode: (typeof Opening)['Type']['mode'], key: string | undefined) => (mode === 'popup' ? Array.fromNullishOr(key) : []).map((shown) => HtmlCommand.ScrollIntoView.make({ ref: Card.at(shown), options: { block: 'nearest', inline: 'nearest' } }).pipe(Command.asNoop));

// --- [KEYBOARD]

const commands = {
    ...Record.map(Struct.pick(hotkeys, ['mute', 'pin', 'duplicate', 'discard', 'close']), (hotkey, action) => ({ hotkey, message: Msg.Ran({ action }) })),
    ...Record.fromEntries((['1', '2', '3', '4', '5', '6', '7', '8', '9'] as const).map((digit) => [digit, { hotkey: { default: `Mod+${digit}`, alternates: [`Mod+Alt+${digit}`] }, message: Msg.Jumped({ ordinal: globalThis.Number(digit) }) }] as const)),
} as const;

const underAlt = (rows: readonly Omit<HtmlKeyboard.Shortcut<typeof Msg.Type>, 'alt' | 'whileTyping'>[]) => [false, true].flatMap((alt) => rows.map((row) => ({ ...row, alt, whileTyping: true })));

const steps = (backward: string, forward: string) => [
    { key: backward, repeat: true, message: Msg.Stepped({ delta: -1, invoked: false }) },
    { key: forward, repeat: true, message: Msg.Stepped({ delta: 1, invoked: false }) },
];

const sheetKeys = HtmlKeyboard.shortcuts(underAlt([{ key: 'Escape', message: Msg.ActionsChanged({ query: Option.none() }) }]));

const stripKeys = [
    ...underAlt([{ key: 'Escape', message: Msg.Cancelled({ blurred: false }) }, ...steps('ArrowUp', 'ArrowDown')]),
    ...[false, true].flatMap((alt) => [false, true].map((shift) => ({ key: 'Tab', alt, shift, whileTyping: true, repeat: true, message: Msg.Stepped({ delta: shift ? -1 : 1, invoked: alt }) }))),
    { key: 'Enter', alt: true, whileTyping: true, message: Msg.SplitToggled() },
    { key: 'Enter', whileTyping: true, message: Msg.Committed({}) },
    { key: 'Backspace', meta: true, whileTyping: true, message: Msg.Ran({ action: 'close' }) },
];

const heldKeys = underAlt(['Backspace', 'Delete'].map((key) => ({ key, message: Msg.Ran({ action: 'close' }) })));

// --- [CARDS]

const icon = (h: Html.H<typeof Msg.Type>, name: string, label?: string) => h.span.class(`icon icon-${name}`).attrs(label === undefined ? HIDDEN : { role: 'img', 'aria-label': label });

const groupDot = (h: Html.H<typeof Msg.Type>, color: string) => h.span.class('group-dot').attr('data-group-color', color);

const highlight = (h: Html.H<typeof Msg.Type>, text: string, spans: readonly (readonly [number, number])[]) => SearchMatcher.segments(text, spans).map(({ text: part, matched }, at) => (matched ? h.mark.key(`${at}`).class('match').children(part) : part));

const card = (h: Html.H<typeof Msg.Type>, { item, ranges }: ReturnType<typeof SwitcherEntry.search>[number], preview: Blob | null | undefined, hero: boolean, x?: number, scale?: number) => {
    const { key, title, url, host, tab } = item;
    const icons = h.span
        .class('card-icons')
        .children(
            tab?.group && groupDot(h, tab.group.color),
            url === '' ? undefined : h.img.attrs({ src: browser.runtime.getURL(`/_favicon/?${new URLSearchParams({ pageUrl: url, size: '64' }).toString()}`), alt: '', width: '13', height: '13' }),
            tab?.pinned === true && (hero || x === undefined) ? icon(h, 'pin', localized('pinned')) : undefined,
            tab?.asleep === true ? icon(h, 'asleep', localized('asleep')) : undefined,
        );
    return h.div
        .key(key)
        .ref(Card.at(key))
        .class('card')
        .attrs({ id: `card-${key}`, role: 'option', 'aria-selected': `${hero}`, 'data-tab': key, 'data-asleep': tab?.asleep === true ? 'true' : undefined })
        .style(x === undefined ? {} : { inlineSize: `${STRIP.width}px`, translate: `${x}px 0`, scale: `${scale}` })
        .on('click', Msg.Committed({ key }))
        .children(
            h.div.class('card-preview').children(preview instanceof Blob ? BitmapCanvas(h, { key: `preview-${key}`, props: { source: preview, subject: url, alt: DECORATIVE_ALT } }) : undefined),
            tab?.audible === true || tab?.muted === true ? h.span.class('badge-audio').children(tab.muted ? icon(h, 'muted', localized('muted')) : icon(h, 'audible', localized('audible'))) : undefined,
            h.div.class('card-caption').children(icons, h.div.class('card-text').children(h.span.class('card-title').children(highlight(h, title, ranges('title'))), h.span.class('card-host').children(highlight(h, host, ranges('host'))))),
        );
};

// --- [COMPONENT]

const ActionCombobox = makeCombobox({ value: SwitcherEntry.Action });

const { isAnyOf } = SwitcherSession.State;
const isStepping = isAnyOf(['Arming', 'Holding']);
const { Holding, Latched } = SwitcherSession.State.cases;

const SwitcherView = Html.component({ name: 'SwitcherView', props: Opening, model: Model, message: Msg }).make({
    init: ($) => {
        const { mode, width, held, hostTabId, delta, recent, list } = $.props;
        const selected = recent.step(
            list.open.flatMap(({ tab }) => Array.fromNullishOr(tab)),
            hostTabId,
            delta,
        );
        const activeKey = selected.pipe(
            Option.map(({ id }) => SwitcherEntry.keyOf(id)),
            Option.getOrUndefined,
        );
        const { activeIndex, capacity } = layoutOf({ activeKey, startIndex: 0, stripWidth: width }, SwitcherEntry.search(list, ''));
        return $.set({ ready: false, focused: false, copyRefused: false, list, session: held ? Holding.make({}) : Latched.make({ query: '', isModifierHeld: false }), query: '', actions: Option.none(), previews: {}, activeKey, startIndex: activeIndex - Math.floor(capacity / 2), stripWidth: width }).run(
            reportPaint,
            ...(held ? [] : [focusQuery]),
            ...reveal(mode, activeKey),
        );
    },
    head: ({ props }) => [HtmlHead.style(props.css, { key: 'theme' }), ...(props.incognito ? [HtmlHead.htmlData('data-incognito', '')] : [])],
    subscriptions: ({ model, props }) => {
        const { list, query, session, previews } = model;
        const stepping = isStepping(session);
        const sheet = Option.isSome(model.actions);
        const blank = query === '';
        const held = SwitcherSession.isHeld(session);
        const alongText = props.rtl ? steps('ArrowRight', 'ArrowLeft') : steps('ArrowLeft', 'ArrowRight');
        const keys = HtmlKeyboard.shortcuts([...stripKeys, ...(stepping ? heldKeys : []), ...(stepping || blank ? underAlt(alongText) : [])]);
        const results = SwitcherEntry.search(list, query);
        const url = results.find(({ item }) => item.key === model.activeKey)?.item.url ?? '';
        const drawn = props.mode === 'popup' ? results : layoutOf(model, results).items.flatMap(({ index }) => Array.fromNullishOr(results[index]));
        const missing = Array.dedupe(drawn.map(({ item }) => item.url)).filter((shown) => shown !== '' && !(shown in previews));
        return [
            received,
            listed(props.hostTabId, props.recent),
            missing.length > 0 && pictured(missing),
            url !== '' && copied(url),
            HtmlSubscription.onWindow('focus', Msg.Focused()),
            props.mode === 'overlay' && model.focused && HtmlSubscription.onWindow('blur', Msg.Blurred()),
            HtmlSubscription.onDocument('keydown', sheet ? sheetKeys : keys, { capture: true, preventDefault: true }),
            Shortcuts({ sheet: { hotkey: sheetHotkey } }, () => Msg.ActionsToggled()),
            !sheet && Shortcuts(commands, (id) => commands[id].message),
            Subscription.make(
                'keyReleased',
                Stream.suspend(() =>
                    Stream.fromEventListener<KeyboardEvent>(document, 'keyup', { capture: true }).pipe(
                        Stream.filter(({ altKey, ctrlKey, metaKey }) => !(altKey || ctrlKey || metaKey)),
                        Stream.map(() => Msg.Released()),
                    ),
                ),
            ),
            held &&
                Subscription.make(
                    'released',
                    Stream.suspend(() => Stream.map(SwitcherSession.modifierRelease(document), () => Msg.Released())),
                ),
            held &&
                !sheet &&
                Subscription.make(
                    'typed',
                    Stream.suspend(() => Stream.map(SwitcherSession.letters(document), (text) => Msg.Typed({ text }))),
                ),
        ];
    },
    update: ($, message) => {
        const { model } = $;
        const { mode, hostTabId } = $.props;
        const found = SwitcherEntry.search(model.list, model.query);
        const results = found.map(({ item }) => item);
        const { activeIndex, capacity } = layoutOf(model, found);
        const entryOf = (key: string | undefined) => results.find((entry) => entry.key === key);
        const selected = entryOf(model.activeKey);
        const leave = () => $.evolve({ session: SwitcherSession.initial, actions: Option.none() }).run(...leaving);
        const perform = (entry: SwitcherEntry, action: typeof SwitcherEntry.Action.Type) => Perform.make({ entry, action, ...Record.getSomes({ host: Array.findFirst(model.list.open, ({ tab }) => tab?.id === hostTabId) }) });
        const commit = (entry: SwitcherEntry | undefined) => (entry === undefined ? leave() : $.evolve({ session: SwitcherSession.initial }).run(perform(entry, 'open'), ...leaving));
        const show = (patch: Partial<typeof Model.Type>, wanted = model.activeKey, ...then: readonly (typeof focusQuery)[]) => {
            const next = { ...model, ...patch };
            const shown = SwitcherEntry.search(next.list, next.query);
            const activeKey = (shown.find(({ item }) => item.key === wanted) ?? shown[Number.min(activeIndex, shown.length - 1)])?.item.key;
            return $.set({ ...next, activeKey, startIndex: layoutOf({ ...next, activeKey }, shown).startIndex }).run(...then, ...reveal(mode, activeKey));
        };
        const search = (query: string, ...then: readonly (typeof focusQuery)[]) => show({ query, session: SwitcherSession.transition(model.session, SwitcherSession.Event.Queried({ query })) }, SwitcherEntry.search(model.list, query)[0]?.item.key, ...then);
        const step = (delta: number, invoked: boolean) => show({ copyRefused: false, session: invoked && mode === 'overlay' ? SwitcherSession.transition(model.session, SwitcherSession.Event.Invoked()) : model.session }, results.at((activeIndex + delta) % results.length)?.key);
        const actionItem = (entry: SwitcherEntry, action: typeof SwitcherEntry.Action.Type) => (action === 'open' ? commit(entry) : $.evolve({ actions: Option.none() }).run(perform(entry, action), focusQuery));
        const run = (action: typeof SwitcherEntry.Action.Type) => (selected === undefined ? $.evolve({ actions: Option.none() }) : actionItem(selected, action));
        const release = () => (isStepping(model.session) ? commit(selected) : $.evolve({ session: SwitcherSession.transition(model.session, SwitcherSession.Event.Released()) }));
        const changeActions = (query: Option.Option<string>) => {
            const open = Option.isSome(query);
            const session = open && !SwitcherSession.State.guards.Latched(model.session) ? SwitcherSession.transition(model.session, SwitcherSession.Event.Queried({ query: model.query })) : model.session;
            return $.evolve({ actions: query, session }).run(...(open === Option.isSome(model.actions) ? [] : [open ? focusActions : focusQuery]));
        };
        return Msg.match(message, {
            Received: ({ message: incoming }) => Message.ToSwitcher.match(incoming, { Init: () => model, Step: ({ delta }) => step(delta, true), Released: release, Previews: ({ sendPreviews }) => $.evolve({ previews: { ...model.previews, ...sendPreviews } }) }),
            Listed: ({ list }) => show({ list }),
            Replaced: (change) => {
                const removed = SwitcherEntry.keyOf(change.removed);
                const added = SwitcherEntry.keyOf(change.added);
                const open = model.list.open.map((entry) => (entry.key === removed && entry.tab !== undefined ? { ...entry, key: added, tab: { ...entry.tab, id: change.added } } : entry));
                return show({ list: { ...model.list, open } }, selected?.key === removed ? added : undefined);
            },
            CopyRefused: () => $.evolve({ copyRefused: true }),
            Painted: () => $.evolve({ ready: true }).run(Send.make({ message: Message.FromSwitcher.cases.Painted.make({}) })),
            Measured: ({ width }) => show({ stripWidth: width }),
            Stepped: ({ delta, invoked }) => step(delta, invoked),
            Paged: ({ direction }) => show({}, results[Number.clamp(activeIndex + direction * capacity, { minimum: 0, maximum: results.length - 1 })]?.key),
            Pointed: ({ key }) => show({}, key),
            Released: () => (SwitcherSession.isHeld(model.session) ? release() : model),
            Queried: ({ query }) => search(query),
            Typed: ({ text }) => search(`${model.query}${text}`, focusQuery),
            Committed: ({ key }) => commit(key === undefined ? selected : entryOf(key)),
            Jumped: ({ ordinal }) => (results[ordinal - 1] === undefined ? model : commit(results[ordinal - 1])),
            Cancelled: ({ blurred }) => (blurred && model.focused ? model : leave()),
            Focused: () => $.evolve({ focused: true }).run(Option.isSome(model.actions) ? focusActions : focusQuery),
            Blurred: () => $.evolve({ focused: false }).run(HtmlCommand.waitForPaint(() => Msg.Cancelled({ blurred: true }))),
            ActionsChanged: ({ query }) => changeActions(query),
            ActionsToggled: () => changeActions(Option.isSome(model.actions) ? Option.none() : Option.some('')),
            Ran: ({ action }) => run(action),
            SplitToggled: () => (selected?.tab === undefined ? model : run(selected.tab.splitViewId === undefined ? 'split' : 'unsplit')),
        });
    },
    view: (h, model) => {
        const { mode, rtl, hostTabId } = h.props;
        const { list, query, previews, actions } = model;
        const overlay = mode === 'overlay';
        const results = SwitcherEntry.search(list, query);
        const layout = layoutOf(model, results);
        const selected = results[layout.activeIndex]?.item;
        const along = (position: number) => (rtl ? -position : position);

        const pager = (edge: 'prev' | 'next', count: number) =>
            h.button
                .class(`overflow-chip ${edge}`)
                .attrs({ type: 'button', 'aria-label': localized(edge === 'prev' ? 'previous_tabs' : 'next_tabs', `${count}`), 'aria-hidden': count === 0 ? 'true' : undefined, tabindex: count === 0 ? '-1' : '0' })
                .disabled(count === 0)
                .on('click', Msg.Paged({ direction: edge === 'prev' ? -1 : 1 }))
                .children(h.span.children((edge === 'prev') === rtl ? `${count} ›` : `‹ ${count}`));
        const drawn = overlay ? layout.items : results.map((_result, index) => ({ index, scale: 1, position: 0 }));
        const cards = drawn.flatMap(({ index, scale, position }) => Array.fromNullishOr(results[index]).map((result) => h.lazy(card, result, previews[result.item.url], index === layout.activeIndex, ...(overlay ? ([along(position), scale] as const) : []))));
        const bridges = (overlay ? layout.pairs : []).map(({ index, position, size }) =>
            h.div
                .key(`bridge-${index}`)
                .class('split-bridge')
                .attrs(HIDDEN)
                .style({ inlineSize: `${Number.max(0, size - 16)}px`, translate: `${along(position)}px 0` }),
        );
        const listbox = h.div
            .class('cards')
            .attrs({ id: 'cards', role: 'listbox', 'aria-orientation': overlay ? 'horizontal' : 'vertical', 'aria-label': localized('cards') })
            .onMount(Hover({ item: 'data-tab', current: model.activeKey }).pipe(Mount.map(Option.match({ onNone: () => Component.noop, onSome: (key) => Msg.Pointed({ key }) }))))
            .children(cards.length === 0 ? h.p.class('empty').children(localized('none')) : cards);

        // --- [SEARCH_BAR]

        const { host = '', tab } = selected ?? {};
        const details = [
            selected !== undefined && tab === undefined ? h.span.class('tab-tag').children(localized('recently_closed')) : undefined,
            model.copyRefused
                ? h.span
                      .class('tab-tag')
                      .attr('role', 'status')
                      .children(localized('copy_refused', formatForDisplay(hotkeys.copy)))
                : undefined,
            tab?.elsewhere === true ? h.span.class('tab-tag').children(localized('other_window')) : undefined,
            tab !== undefined && tab.copies > 1 ? h.span.class('tab-tag').children(`×${tab.copies}`) : undefined,
            tab?.splitViewId === undefined ? undefined : h.span.class('tab-tag').children(icon(h, 'split', localized('split_view'))),
            ...(tab?.group === undefined || tab.group.title === '' ? [] : [groupDot(h, tab.group.color), h.span.class('tab-group').children(tab.group.title), h.span.attrs(HIDDEN).children('·')]),
            ...(host === '' ? [] : [h.span.class('tab-host').children(host), h.span.attrs(HIDDEN).children('·')]),
            h.span.class('tab-position').children(`${selected === undefined ? 0 : layout.activeIndex + 1}/${results.length}`),
        ];
        const queryInput = h.input
            .ref(Query)
            .class('query-input')
            .attrs({ ...INPUT_BASE, role: 'combobox', 'aria-controls': 'cards', 'aria-expanded': 'true', 'aria-autocomplete': 'list', 'aria-label': localized('query'), 'aria-activedescendant': selected && `card-${selected.key}`, placeholder: localized('search_placeholder') })
            .value(query)
            .on('input', ({ value }) => Msg.Queried({ query: value }))
            .on('pointerdown', Msg.Queried({ query }));
        const sheetButton = h.button
            .class('kbd-chip')
            .attrs({ type: 'button', 'aria-label': `${localized('actions')} ${formatForDisplay(sheetHotkey)}`, 'aria-keyshortcuts': formatForAria(sheetHotkey) ?? undefined, 'aria-expanded': `${Option.isSome(actions)}` })
            .on('click', Msg.ActionsToggled())
            .children(formatForDisplay(sheetHotkey));

        // --- [ACTION_SHEET]

        const labels = { ...LABELS, ...(tab === undefined && { open: 'action_restore' as const }), ...(tab?.muted === true && { mute: 'action_unmute' as const }), ...(tab?.pinned === true && { pin: 'action_unpin' as const }) };
        const items =
            selected === undefined
                ? []
                : SwitcherEntry.actions(
                      selected,
                      list.open.find((entry) => entry.tab?.id === hostTabId),
                  ).map((value) => ({ value, label: localized(labels[value]) }));
        const sheet = Option.map(actions, (inputValue) =>
            ActionCombobox(h, {
                key: 'actions',
                props: { inline: true, open: true, autoHighlight: true, inputValue, value: null, items },
                onEmit: {
                    RequestedOpen: Function.constUndefined,
                    RequestedClose: () => Msg.ActionsChanged({ query: Option.none() }),
                    RequestedInputValue: ({ inputValue: next }) => Msg.ActionsChanged({ query: Option.some(next) }),
                    Picked: ({ value }) => (Predicate.isString(value) ? Msg.Ran({ action: value }) : undefined),
                    Highlighted: Function.constUndefined,
                    Settled: Function.constUndefined,
                },
                view: (combobox) =>
                    h.div.class('action-sheet').children(
                        combobox.input(
                            h.input
                                .ref(Actions)
                                .class('action-input')
                                .attrs({ ...INPUT_BASE, placeholder: localized('actions_placeholder'), 'aria-label': localized('actions') }),
                        ),
                        combobox.empty(h.div.class('action-empty')).children(localized('actions_empty')),
                        combobox.list(h.div.class('action-list')).children(
                            combobox.items.map(({ value, label }) =>
                                combobox
                                    .item({ element: h.div.class('action-item'), value })
                                    .attr('aria-keyshortcuts', formatForAria(hotkeys[value]) ?? undefined)
                                    .children(h.span.children(label), h.kbd.class('action-kbd').children(formatForDisplay(hotkeys[value]))),
                            ),
                        ),
                    ),
            }),
        ).pipe(Option.getOrUndefined);
        return h.div
            .class('panel')
            .attrs({ 'data-mode': mode, 'data-latched': `${SwitcherSession.State.guards.Latched(model.session)}`, 'data-ready': `${model.ready}` })
            .onMount(PanelSize())
            .children(
                h.div.class('strip').children(overlay ? pager('prev', layout.previousCount) : undefined, listbox, ...bridges, overlay ? pager('next', layout.nextCount) : undefined),
                h.search.class('search-bar').children(
                    overlay
                        ? h.div
                              .class('selected-indicator')
                              .attrs(HIDDEN)
                              .style({ '--indicator-x': `${along(layout.items.find(({ offset }) => offset === 0)?.position ?? 0)}px` })
                        : undefined,
                    icon(h, 'search'),
                    queryInput,
                    h.div.class('tab-details').children(...details, sheetButton),
                ),
                sheet,
            );
    },
});

const openSwitcher = Effect.gen(function* () {
    const mode = globalThis.top === globalThis.window ? 'popup' : 'overlay';
    const port = yield* ExtensionPort.open(browser.runtime.connect({ name: location.hash.slice(1) }), { incoming: Message.ToSwitcher, outgoing: Message.FromSwitcher });
    const [[init, messages], tab, read] = yield* Effect.all(
        [port.messages.pipe(Stream.peel(Sink.head())), ExtensionError.call<chrome.tabs.Tab | undefined>('host tab', () => (mode === 'popup' ? browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([active]) => active) : browser.tabs.getCurrent())), SwitcherEntry.query],
        { concurrency: 'unbounded' },
    );
    const { css, recent, held, delta } = yield* Effect.fromOption(Option.filter(init, Message.ToSwitcher.guards.Init));
    const failed = yield* Deferred.make<void>();
    const hostTabId = tab?.id ?? browser.tabs.TAB_ID_NONE;
    const send = (message: typeof Message.FromSwitcher.Type) => Effect.ignoreCause(port.send(message));
    const services = Layer.merge(Layer.succeed(SwitcherPort, { messages, send }), Send.toLayer(Effect.succeed(({ message }) => send(message))));
    yield* BrowserHost.mountEffect(SwitcherView, { mode, css, width: innerWidth, recent, held, delta, hostTabId, incognito: browser.extension.inIncognitoContext, rtl: document.documentElement.matches(':dir(rtl)'), list: SwitcherEntry.list(read, hostTabId, recent) }, document.body, {
        fallback: (_failure, h) => {
            Deferred.doneUnsafe(failed, Effect.void);
            return h.p();
        },
    }).pipe(Effect.provide(services));
    yield* Deferred.await(failed);
}).pipe(Effect.catchNoSuchElement, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { openSwitcher };
