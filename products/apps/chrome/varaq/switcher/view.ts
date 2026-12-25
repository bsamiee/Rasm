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

const ACTIONS = {
    open: { hotkey: 'Enter', label: (tab) => (tab === undefined ? 'action_restore' : 'action_switch') },
    split: { hotkey: 'Alt+Enter', label: () => 'action_split' },
    unsplit: { hotkey: 'Alt+Enter', label: () => 'action_unsplit' },
    copy: { hotkey: 'Mod+C', label: () => 'action_copy_url' },
    mute: { hotkey: { default: 'Control+M', alternates: ['Control+Alt+M'] }, label: (tab) => (tab?.muted === true ? 'action_unmute' : 'action_mute') },
    pin: { hotkey: { default: 'Control+P', alternates: ['Control+Alt+P'] }, label: (tab) => (tab?.pinned === true ? 'action_unpin' : 'action_pin') },
    duplicate: { hotkey: { default: 'Control+D', alternates: ['Control+Alt+D'] }, label: () => 'action_duplicate' },
    discard: { hotkey: { default: 'Control+S', alternates: ['Control+Alt+S'] }, label: () => 'action_sleep' },
    close: { hotkey: { default: 'Control+Shift+Backspace', mac: 'Control+W', alternates: ['Control+W', 'Control+Alt+W', 'Control+Alt+Shift+Backspace'] }, label: () => 'action_close' },
} as const satisfies Record<typeof SwitcherEntry.Action.Type, { readonly hotkey: unknown; readonly label: (tab: SwitcherEntry['tab']) => keyof typeof messages }>;

const PAGERS = { prev: { label: 'previous_tabs', direction: -1 }, next: { label: 'next_tabs', direction: 1 } } as const satisfies Record<string, { readonly label: keyof typeof messages; readonly direction: number }>;

const sheetHotkey = { default: 'Mod+K', alternates: ['Mod+Alt+K'] } as const;

const Query = Html.ref('Query', 'input');
const Actions = Html.ref('Actions', 'input');
const Card = Html.ref('Card', 'div');

// --- [TYPES] ---------------------------------------------------------------------------

const Opening = Schema.Struct({ ...Struct.Record(['isOverlay', 'isIncognito', 'isRtl', 'isHeld'], Schema.Boolean), css: Schema.String, width: Schema.Finite, hostTabId: Schema.Int, delta: Schema.Int, recent: RecentTabs, list: SwitcherEntry.List });

const Model = Schema.Struct({
    ...Struct.Record(['isReady', 'isFocused', 'isCopyRefused'], Schema.Boolean),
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
    Stepped: { delta: Schema.Int, isInvocation: Schema.Boolean },
    Paged: { direction: Schema.Literals([-1, 1]) },
    Pointed: { key: Schema.String },
    Released: {},
    Queried: { query: Schema.String },
    Typed: { text: Schema.String },
    Committed: { key: Schema.optionalKey(Schema.String) },
    Jumped: { ordinal: Schema.Int },
    Cancelled: { isBlur: Schema.Boolean },
    Focused: {},
    Blurred: {},
    ActionsChanged: { query: Schema.Option(Schema.String) },
    ActionsToggled: {},
    Ran: { action: SwitcherEntry.Action },
    SplitToggled: {},
});

class SwitcherPort extends Context.Service<SwitcherPort, { readonly messages: Stream.Stream<typeof Message.ToSwitcher.Type>; readonly send: (message: typeof Message.FromSwitcher.Type) => Effect.Effect<void> }>()('@rasm/varaq/switcher/view/SwitcherPort') {}
class Send extends Command.Service<Send>()('Switcher.send', { args: { message: Message.FromSwitcher } }) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const getMessage = (key: keyof typeof messages, ...substitutions: readonly string[]): string => browser.i18n.getMessage(key, [...substitutions]);

// --- [COMMANDS]

const Perform = Command.make('Switcher.perform', { args: { entry: SwitcherEntry, action: SwitcherEntry.Action, host: Schema.optionalKey(SwitcherEntry) } }, ({ entry, action, host }) =>
    SwitcherEntry.perform(entry, action, host).pipe(
        Effect.as(Component.noop),
        Effect.tapCause((cause) => Effect.logWarning(cause)),
        Effect.orElseSucceed(() => (action === 'copy' ? Msg.CopyRefused() : Component.noop)),
    ),
);
const closeWindow = Command.make('Switcher.closeWindow', {}, () => Effect.sync(() => globalThis.close()).pipe(Effect.as(Component.noop))).make({});
const leaveCommands = [Send.make({ message: Message.FromSwitcher.cases.Closed.make({}) }), closeWindow];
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

const portMessages = Subscription.make('portMessages', Stream.unwrap(SwitcherPort.useSync(({ messages }) => Stream.map(messages, (message) => Msg.Received({ message })))));

const subscribeToTabs = (hostTabId: number, recent: RecentTabs) =>
    Subscription.make('tabs', hostTabId, () =>
        Stream.unwrap(
            Effect.map(Ref.make(recent), (current) => {
                const replacements = Stream.callback<typeof RecentTabs.Change.cases.Replaced.Type>((queue) => listen(browser.tabs.onReplaced, (added, removed) => Queue.offer(queue, RecentTabs.Change.cases.Replaced.make({ added, removed })))).pipe(
                    Stream.tap((change) => Ref.update(current, (recentTabs) => recentTabs.record(change))),
                    Stream.map(({ added, removed }) => Msg.Replaced({ added, removed })),
                );
                const lists = SwitcherEntry.changes.pipe(
                    Stream.mapEffect(() => Effect.zipWith(SwitcherEntry.query, Ref.get(current), (snapshot, recentTabs) => Msg.Listed({ list: SwitcherEntry.list(snapshot, hostTabId, recentTabs) }))),
                    Stream.catchCause((cause) => cause.pipe(Effect.logWarning, Stream.fromEffect, Stream.drain)),
                );
                return Stream.merge(replacements, lists);
            }),
        ),
    );

const answerCopy = (deps: string) =>
    Subscription.make('copy', deps, (url) =>
        Stream.callback<never>(() =>
            Effect.map(Effect.abortSignal, (signal) =>
                ['beforecopy', 'copy'].forEach((name) =>
                    document.addEventListener(
                        name,
                        (event) => {
                            const { activeElement } = document;
                            const hasSelection = activeElement instanceof HTMLInputElement && activeElement.selectionStart !== activeElement.selectionEnd;
                            (hasSelection ? undefined : event)?.preventDefault();
                            (hasSelection || !(event instanceof ClipboardEvent) ? undefined : event.clipboardData)?.setData('text/plain', url);
                        },
                        { signal },
                    ),
                ),
            ),
        ),
    );

const requestPreviews = (urls: readonly string[]) => Subscription.make('previews', urls, () => Stream.drain(Stream.fromEffect(SwitcherPort.use(({ send }) => send(Message.FromSwitcher.cases.Previews.make({ urls }))))));

// --- [STRIP]

const computeLayout = ({ activeKey, startIndex, stripWidth }: Pick<typeof Model.Type, 'activeKey' | 'startIndex' | 'stripWidth'>, results: ReturnType<typeof SwitcherEntry.search>) => {
    const getSplitViewId = (index: number) => results[index]?.item.tab?.splitViewId;
    const activeIndex = Number.max(
        0,
        results.findIndex(({ item }) => item.key === activeKey),
    );
    return { activeIndex, ...CollectionHero.computeLayout(STRIP, { count: results.length, activeIndex, availableSize: stripWidth - STRIP_PADDING, startIndex, isPair: (previous, next) => getSplitViewId(previous) !== undefined && getSplitViewId(previous) === getSplitViewId(next) }) };
};

const reveal = (isOverlay: boolean, key: string | undefined) => (isOverlay ? [] : Array.fromNullishOr(key)).map((visibleKey) => HtmlCommand.ScrollIntoView.make({ ref: Card.at(visibleKey), options: { block: 'nearest', inline: 'nearest' } }).pipe(Command.asNoop));

// --- [KEYBOARD]

const commands = {
    ...Record.map(Struct.pick(ACTIONS, ['mute', 'pin', 'duplicate', 'discard', 'close']), ({ hotkey }, action) => ({ hotkey, message: Msg.Ran({ action }) })),
    ...Record.fromEntries((['1', '2', '3', '4', '5', '6', '7', '8', '9'] as const).map((digit) => [digit, { hotkey: { default: `Mod+${digit}`, alternates: [`Mod+Alt+${digit}`] }, message: Msg.Jumped({ ordinal: globalThis.Number(digit) }) }] as const)),
} as const;

const allowAlt = (rows: readonly Omit<HtmlKeyboard.Shortcut<typeof Msg.Type>, 'alt' | 'whileTyping'>[]) => [false, true].flatMap((alt) => rows.map((row) => ({ ...row, alt, whileTyping: true })));

const createStepKeys = (backward: string, forward: string) => [
    { key: backward, repeat: true, message: Msg.Stepped({ delta: -1, isInvocation: false }) },
    { key: forward, repeat: true, message: Msg.Stepped({ delta: 1, isInvocation: false }) },
];

const sheetKeys = HtmlKeyboard.shortcuts(allowAlt([{ key: 'Escape', message: Msg.ActionsChanged({ query: Option.none() }) }]));

const stripKeys = [
    ...allowAlt([{ key: 'Escape', message: Msg.Cancelled({ isBlur: false }) }, ...createStepKeys('ArrowUp', 'ArrowDown')]),
    ...[false, true].flatMap((alt) => [false, true].map((shift) => ({ key: 'Tab', alt, shift, whileTyping: true, repeat: true, message: Msg.Stepped({ delta: shift ? -1 : 1, isInvocation: alt }) }))),
    { key: 'Enter', alt: true, whileTyping: true, message: Msg.SplitToggled() },
    { key: 'Enter', whileTyping: true, message: Msg.Committed({}) },
    { key: 'Backspace', meta: true, whileTyping: true, message: Msg.Ran({ action: 'close' }) },
];

const closeKeys = allowAlt(['Backspace', 'Delete'].map((key) => ({ key, message: Msg.Ran({ action: 'close' }) })));

// --- [CARDS]

const drawIcon = (h: Html.H<typeof Msg.Type>, name: string, label?: string) => h.span.class(`icon icon-${name}`).attrs(label === undefined ? HIDDEN : { role: 'img', 'aria-label': label });

const drawGroupDot = (h: Html.H<typeof Msg.Type>, color: string) => h.span.class('group-dot').attr('data-group-color', color);

const highlight = (h: Html.H<typeof Msg.Type>, text: string, spans: readonly (readonly [number, number])[]) => SearchMatcher.segments(text, spans).map(({ text: segment, matched }, index) => (matched ? h.mark.key(`${index}`).class('match').children(segment) : segment));

const drawCard = (h: Html.H<typeof Msg.Type>, { item, ranges }: ReturnType<typeof SwitcherEntry.search>[number], preview: Blob | null | undefined, isActive: boolean, x?: number, scale?: number) => {
    const { key, title, url, host, tab } = item;
    const icons = h.span
        .class('card-icons')
        .children(
            tab?.group && drawGroupDot(h, tab.group.color),
            url === '' ? undefined : h.img.attrs({ src: browser.runtime.getURL(`/_favicon/?${new URLSearchParams({ pageUrl: url, size: '64' }).toString()}`), alt: '', width: '13', height: '13' }),
            tab?.pinned === true && (isActive || x === undefined) ? drawIcon(h, 'pin', getMessage('pinned')) : undefined,
            tab?.asleep === true ? drawIcon(h, 'asleep', getMessage('asleep')) : undefined,
        );
    return h.div
        .key(key)
        .ref(Card.at(key))
        .class('card')
        .attrs({ id: `card-${key}`, role: 'option', 'aria-selected': `${isActive}`, 'data-tab': key, 'data-asleep': tab?.asleep === true ? 'true' : undefined })
        .style(x === undefined ? {} : { inlineSize: `${STRIP.width}px`, translate: `${x}px 0`, scale: `${scale}` })
        .on('click', Msg.Committed({ key }))
        .children(
            h.div.class('card-preview').children(preview instanceof Blob ? BitmapCanvas(h, { key: `preview-${key}`, props: { source: preview, subject: url, alt: DECORATIVE_ALT } }) : undefined),
            tab?.audible === true || tab?.muted === true ? h.span.class('badge-audio').children(tab.muted ? drawIcon(h, 'muted', getMessage('muted')) : drawIcon(h, 'audible', getMessage('audible'))) : undefined,
            h.div.class('card-caption').children(icons, h.div.class('card-text').children(h.span.class('card-title').children(highlight(h, title, ranges('title'))), h.span.class('card-host').children(highlight(h, host, ranges('host'))))),
        );
};

// --- [COMPONENT]

const ActionCombobox = makeCombobox({ value: SwitcherEntry.Action });

const { isAnyOf } = SwitcherSession.State;
const isStepping = isAnyOf(['Arming', 'Holding']);
const { Holding, Latched } = SwitcherSession.State.cases;

const Switcher = Html.component({ name: 'Switcher', props: Opening, model: Model, message: Msg }).make({
    init: ($) => {
        const { isOverlay, width, isHeld, hostTabId, delta, recent, list } = $.props;
        const selected = recent.step(
            list.open.flatMap(({ tab }) => Array.fromNullishOr(tab)),
            hostTabId,
            delta,
        );
        const activeKey = selected.pipe(
            Option.map(({ id }) => SwitcherEntry.keyOf(id)),
            Option.getOrUndefined,
        );
        const { activeIndex, capacity } = computeLayout({ activeKey, startIndex: 0, stripWidth: width }, SwitcherEntry.search(list, ''));
        return $.set({ isReady: false, isFocused: false, isCopyRefused: false, list, session: isHeld ? Holding.make({}) : Latched.make({ query: '', isModifierHeld: false }), query: '', actions: Option.none(), previews: {}, activeKey, startIndex: activeIndex - Math.floor(capacity / 2), stripWidth: width }).run(
            reportPaint,
            ...(isHeld ? [] : [focusQuery]),
            ...reveal(isOverlay, activeKey),
        );
    },
    head: ({ props }) => [HtmlHead.style(props.css, { key: 'theme' }), ...(props.isIncognito ? [HtmlHead.htmlData('data-incognito', '')] : [])],
    subscriptions: ({ model, props }) => {
        const { list, query, session, previews } = model;
        const isSessionStepping = isStepping(session);
        const isSheetOpen = Option.isSome(model.actions);
        const isQueryEmpty = query === '';
        const isModifierHeld = SwitcherSession.isHeld(session);
        const inlineKeys = props.isRtl ? createStepKeys('ArrowRight', 'ArrowLeft') : createStepKeys('ArrowLeft', 'ArrowRight');
        const keys = HtmlKeyboard.shortcuts([...stripKeys, ...(isSessionStepping ? closeKeys : []), ...(isSessionStepping || isQueryEmpty ? allowAlt(inlineKeys) : [])]);
        const results = SwitcherEntry.search(list, query);
        const activeUrl = results.find(({ item }) => item.key === model.activeKey)?.item.url ?? '';
        const visibleResults = props.isOverlay ? computeLayout(model, results).items.flatMap(({ index }) => Array.fromNullishOr(results[index])) : results;
        const missingUrls = Array.dedupe(visibleResults.map(({ item }) => item.url)).filter((url) => url !== '' && !(url in previews));
        return [
            portMessages,
            subscribeToTabs(props.hostTabId, props.recent),
            missingUrls.length > 0 && requestPreviews(missingUrls),
            activeUrl !== '' && answerCopy(activeUrl),
            HtmlSubscription.onWindow('focus', Msg.Focused()),
            props.isOverlay && model.isFocused && HtmlSubscription.onWindow('blur', Msg.Blurred()),
            HtmlSubscription.onDocument('keydown', isSheetOpen ? sheetKeys : keys, { capture: true, preventDefault: true }),
            Shortcuts({ sheet: { hotkey: sheetHotkey } }, () => Msg.ActionsToggled()),
            !isSheetOpen && Shortcuts(commands, (id) => commands[id].message),
            Subscription.make(
                'keyup',
                Stream.suspend(() =>
                    Stream.fromEventListener<KeyboardEvent>(document, 'keyup', { capture: true }).pipe(
                        Stream.filter(({ altKey, ctrlKey, metaKey }) => !(altKey || ctrlKey || metaKey)),
                        Stream.map(() => Msg.Released()),
                    ),
                ),
            ),
            isModifierHeld &&
                Subscription.make(
                    'modifierRelease',
                    Stream.suspend(() => Stream.map(SwitcherSession.modifierRelease(document), () => Msg.Released())),
                ),
            isModifierHeld &&
                !isSheetOpen &&
                Subscription.make(
                    'letters',
                    Stream.suspend(() => Stream.map(SwitcherSession.letters(document), (text) => Msg.Typed({ text }))),
                ),
        ];
    },
    update: ($, message) => {
        const { model } = $;
        const { isOverlay, hostTabId } = $.props;
        const results = SwitcherEntry.search(model.list, model.query);
        const entries = results.map(({ item }) => item);
        const { activeIndex, capacity } = computeLayout(model, results);
        const findEntry = (key: string | undefined) => entries.find((entry) => entry.key === key);
        const selectedEntry = findEntry(model.activeKey);
        const leave = () => $.evolve({ session: SwitcherSession.initial, actions: Option.none() }).run(...leaveCommands);
        const perform = (entry: SwitcherEntry, action: typeof SwitcherEntry.Action.Type) => Perform.make({ entry, action, ...Record.getSomes({ host: Array.findFirst(model.list.open, ({ tab }) => tab?.id === hostTabId) }) });
        const commit = (entry: SwitcherEntry | undefined) => (entry === undefined ? leave() : $.evolve({ session: SwitcherSession.initial }).run(perform(entry, 'open'), ...leaveCommands));
        const updateList = (patch: Partial<typeof Model.Type>, preferredKey = model.activeKey, ...followUps: readonly (typeof focusQuery)[]) => {
            const next = { ...model, ...patch };
            const nextResults = SwitcherEntry.search(next.list, next.query);
            const activeKey = (nextResults.find(({ item }) => item.key === preferredKey) ?? nextResults[Number.min(activeIndex, nextResults.length - 1)])?.item.key;
            return $.set({ ...next, activeKey, startIndex: computeLayout({ ...next, activeKey }, nextResults).startIndex }).run(...followUps, ...reveal(isOverlay, activeKey));
        };
        const search = (query: string, ...followUps: readonly (typeof focusQuery)[]) => updateList({ query, session: SwitcherSession.transition(model.session, SwitcherSession.Event.Queried({ query })) }, SwitcherEntry.search(model.list, query)[0]?.item.key, ...followUps);
        const step = (delta: number, isInvocation: boolean) => updateList({ isCopyRefused: false, session: isInvocation && isOverlay ? SwitcherSession.transition(model.session, SwitcherSession.Event.Invoked()) : model.session }, entries.at((activeIndex + delta) % entries.length)?.key);
        const runAction = (entry: SwitcherEntry, action: typeof SwitcherEntry.Action.Type) => (action === 'open' ? commit(entry) : $.evolve({ actions: Option.none() }).run(perform(entry, action), focusQuery));
        const runOnSelected = (action: typeof SwitcherEntry.Action.Type) => (selectedEntry === undefined ? $.evolve({ actions: Option.none() }) : runAction(selectedEntry, action));
        const release = () => (isStepping(model.session) ? commit(selectedEntry) : $.evolve({ session: SwitcherSession.transition(model.session, SwitcherSession.Event.Released()) }));
        const changeActions = (query: Option.Option<string>) => {
            const isOpen = Option.isSome(query);
            const session = isOpen && !SwitcherSession.State.guards.Latched(model.session) ? SwitcherSession.transition(model.session, SwitcherSession.Event.Queried({ query: model.query })) : model.session;
            return $.evolve({ actions: query, session }).run(...(isOpen === Option.isSome(model.actions) ? [] : [isOpen ? focusActions : focusQuery]));
        };
        return Msg.match(message, {
            Received: ({ message: portMessage }) => Message.ToSwitcher.match(portMessage, { Init: () => model, Step: ({ delta }) => step(delta, true), Released: release, Previews: ({ previews }) => $.evolve({ previews: { ...model.previews, ...previews } }) }),
            Listed: ({ list }) => updateList({ list }),
            Replaced: (change) => {
                const removedKey = SwitcherEntry.keyOf(change.removed);
                const addedKey = SwitcherEntry.keyOf(change.added);
                const openEntries = model.list.open.map((entry) => (entry.key === removedKey && entry.tab !== undefined ? { ...entry, key: addedKey, tab: { ...entry.tab, id: change.added } } : entry));
                return updateList({ list: { ...model.list, open: openEntries } }, selectedEntry?.key === removedKey ? addedKey : undefined);
            },
            CopyRefused: () => $.evolve({ isCopyRefused: true }),
            Painted: () => $.evolve({ isReady: true }).run(Send.make({ message: Message.FromSwitcher.cases.Painted.make({}) })),
            Measured: ({ width }) => updateList({ stripWidth: width }),
            Stepped: ({ delta, isInvocation }) => step(delta, isInvocation),
            Paged: ({ direction }) => updateList({}, entries[Number.clamp(activeIndex + direction * capacity, { minimum: 0, maximum: entries.length - 1 })]?.key),
            Pointed: ({ key }) => updateList({}, key),
            Released: () => (SwitcherSession.isHeld(model.session) ? release() : model),
            Queried: ({ query }) => search(query),
            Typed: ({ text }) => search(`${model.query}${text}`, focusQuery),
            Committed: ({ key }) => commit(key === undefined ? selectedEntry : findEntry(key)),
            Jumped: ({ ordinal }) => (entries[ordinal - 1] === undefined ? model : commit(entries[ordinal - 1])),
            Cancelled: ({ isBlur }) => (isBlur && model.isFocused ? model : leave()),
            Focused: () => $.evolve({ isFocused: true }).run(Option.isSome(model.actions) ? focusActions : focusQuery),
            Blurred: () => $.evolve({ isFocused: false }).run(HtmlCommand.waitForPaint(() => Msg.Cancelled({ isBlur: true }))),
            ActionsChanged: ({ query }) => changeActions(query),
            ActionsToggled: () => changeActions(Option.isSome(model.actions) ? Option.none() : Option.some('')),
            Ran: ({ action }) => runOnSelected(action),
            SplitToggled: () => (selectedEntry?.tab === undefined ? model : runOnSelected(selectedEntry.tab.splitViewId === undefined ? 'split' : 'unsplit')),
        });
    },
    view: (h, model) => {
        const { isOverlay, isRtl, hostTabId } = h.props;
        const { list, query, previews, actions } = model;
        const results = SwitcherEntry.search(list, query);
        const layout = computeLayout(model, results);
        const selectedEntry = results[layout.activeIndex]?.item;
        const mirror = (position: number) => (isRtl ? -position : position);

        const drawPager = (edge: keyof typeof PAGERS, count: number) => {
            const { label, direction } = PAGERS[edge];
            return h.button
                .class(`overflow-chip ${edge}`)
                .attrs({ type: 'button', 'aria-label': getMessage(label, `${count}`), 'aria-hidden': count === 0 ? 'true' : undefined, tabindex: count === 0 ? '-1' : '0' })
                .disabled(count === 0)
                .on('click', Msg.Paged({ direction }))
                .children(h.span.children(mirror(direction) < 0 ? `‹ ${count}` : `${count} ›`));
        };

        const placements = isOverlay ? layout.items : results.map((_result, index) => ({ index, scale: 1, position: 0 }));
        const cards = placements.flatMap(({ index, scale, position }) => Array.fromNullishOr(results[index]).map((result) => h.lazy(drawCard, result, previews[result.item.url], index === layout.activeIndex, ...(isOverlay ? ([mirror(position), scale] as const) : []))));
        const bridges = (isOverlay ? layout.pairs : []).map(({ index, position, size }) =>
            h.div
                .key(`bridge-${index}`)
                .class('split-bridge')
                .attrs(HIDDEN)
                .style({ inlineSize: `${Number.max(0, size - 16)}px`, translate: `${mirror(position)}px 0` }),
        );
        const listbox = h.div
            .class('cards')
            .attrs({ id: 'cards', role: 'listbox', 'aria-orientation': isOverlay ? 'horizontal' : 'vertical', 'aria-label': getMessage('cards') })
            .onMount(Hover({ item: 'data-tab', current: model.activeKey }).pipe(Mount.map(Option.match({ onNone: () => Component.noop, onSome: (key) => Msg.Pointed({ key }) }))))
            .children(cards.length === 0 ? h.p.class('empty').children(getMessage('none')) : cards);

        // --- [SEARCH_BAR]

        const { host = '', tab } = selectedEntry ?? {};
        const details = [
            selectedEntry !== undefined && tab === undefined ? h.span.class('tab-tag').children(getMessage('recently_closed')) : undefined,
            model.isCopyRefused
                ? h.span
                      .class('tab-tag')
                      .attr('role', 'status')
                      .children(getMessage('copy_refused', formatForDisplay(ACTIONS.copy.hotkey)))
                : undefined,
            tab?.isInOtherWindow === true ? h.span.class('tab-tag').children(getMessage('other_window')) : undefined,
            tab !== undefined && tab.copies > 1 ? h.span.class('tab-tag').children(`×${tab.copies}`) : undefined,
            tab?.splitViewId === undefined ? undefined : h.span.class('tab-tag').children(drawIcon(h, 'split', getMessage('split_view'))),
            ...(tab?.group === undefined || tab.group.title === '' ? [] : [drawGroupDot(h, tab.group.color), h.span.class('tab-group').children(tab.group.title), h.span.attrs(HIDDEN).children('·')]),
            ...(host === '' ? [] : [h.span.class('tab-host').children(host), h.span.attrs(HIDDEN).children('·')]),
            h.span.class('tab-position').children(`${selectedEntry === undefined ? 0 : layout.activeIndex + 1}/${results.length}`),
        ];
        const queryInput = h.input
            .ref(Query)
            .class('query-input')
            .attrs({ ...INPUT_BASE, role: 'combobox', 'aria-controls': 'cards', 'aria-expanded': 'true', 'aria-autocomplete': 'list', 'aria-label': getMessage('query'), 'aria-activedescendant': selectedEntry && `card-${selectedEntry.key}`, placeholder: getMessage('search_placeholder') })
            .value(query)
            .on('input', ({ value }) => Msg.Queried({ query: value }))
            .on('pointerdown', Msg.Queried({ query }));
        const sheetButton = h.button
            .class('kbd-chip')
            .attrs({ type: 'button', 'aria-label': `${getMessage('actions')} ${formatForDisplay(sheetHotkey)}`, 'aria-keyshortcuts': formatForAria(sheetHotkey) ?? undefined, 'aria-expanded': `${Option.isSome(actions)}` })
            .on('click', Msg.ActionsToggled())
            .children(formatForDisplay(sheetHotkey));

        // --- [ACTION_SHEET]

        const items =
            selectedEntry === undefined
                ? []
                : SwitcherEntry.actions(
                      selectedEntry,
                      list.open.find((entry) => entry.tab?.id === hostTabId),
                  ).map((value) => ({ value, label: getMessage(ACTIONS[value].label(tab)) }));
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
                                .attrs({ ...INPUT_BASE, placeholder: getMessage('actions_placeholder'), 'aria-label': getMessage('actions') }),
                        ),
                        combobox.empty(h.div.class('action-empty')).children(getMessage('actions_empty')),
                        combobox.list(h.div.class('action-list')).children(
                            combobox.items.map(({ value, label }) =>
                                combobox
                                    .item({ element: h.div.class('action-item'), value })
                                    .attr('aria-keyshortcuts', formatForAria(ACTIONS[value].hotkey) ?? undefined)
                                    .children(h.span.children(label), h.kbd.class('action-kbd').children(formatForDisplay(ACTIONS[value].hotkey))),
                            ),
                        ),
                    ),
            }),
        ).pipe(Option.getOrUndefined);
        return h.div
            .class('panel')
            .attrs({ 'data-overlay': `${isOverlay}`, 'data-latched': `${SwitcherSession.State.guards.Latched(model.session)}`, 'data-ready': `${model.isReady}` })
            .onMount(PanelSize())
            .children(
                h.div.class('strip').children(isOverlay ? drawPager('prev', layout.previousCount) : undefined, listbox, ...bridges, isOverlay ? drawPager('next', layout.nextCount) : undefined),
                h.search.class('search-bar').children(
                    isOverlay
                        ? h.div
                              .class('selected-indicator')
                              .attrs(HIDDEN)
                              .style({ '--indicator-x': `${mirror(layout.items.find(({ offset }) => offset === 0)?.position ?? 0)}px` })
                        : undefined,
                    drawIcon(h, 'search'),
                    queryInput,
                    h.div.class('tab-details').children(...details, sheetButton),
                ),
                sheet,
            );
    },
});

const switcherView = Effect.gen(function* () {
    const isOverlay = globalThis.top !== globalThis.window;
    const port = yield* ExtensionPort.open(browser.runtime.connect({ name: location.hash.slice(1) }), { incoming: Message.ToSwitcher, outgoing: Message.FromSwitcher });
    const [[init, messages], tab, snapshot] = yield* Effect.all(
        [port.messages.pipe(Stream.peel(Sink.head())), ExtensionError.call<chrome.tabs.Tab | undefined>('host tab', () => (isOverlay ? browser.tabs.getCurrent() : browser.tabs.query({ active: true, lastFocusedWindow: true }).then(([active]) => active))), SwitcherEntry.query],
        { concurrency: 'unbounded' },
    );
    const { css, recent, isHeld, delta } = yield* Effect.fromOption(Option.filter(init, Message.ToSwitcher.guards.Init));
    const failed = yield* Deferred.make<void>();
    const hostTabId = tab?.id ?? browser.tabs.TAB_ID_NONE;
    const send = (message: typeof Message.FromSwitcher.Type) => Effect.ignoreCause(port.send(message));
    const services = Layer.merge(Layer.succeed(SwitcherPort, { messages, send }), Send.toLayer(Effect.succeed(({ message }) => send(message))));
    yield* BrowserHost.mountEffect(Switcher, { isOverlay, css, width: innerWidth, recent, isHeld, delta, hostTabId, isIncognito: browser.extension.inIncognitoContext, isRtl: document.documentElement.matches(':dir(rtl)'), list: SwitcherEntry.list(snapshot, hostTabId, recent) }, document.body, {
        fallback: (_failure, h) => {
            Deferred.doneUnsafe(failed, Effect.void);
            return h.p();
        },
    }).pipe(Effect.provide(services));
    yield* Deferred.await(failed);
}).pipe(Effect.catchNoSuchElement, Effect.scoped);

// --- [EXPORTS] -------------------------------------------------------------------------

export { switcherView };
