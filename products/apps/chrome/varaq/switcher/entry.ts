import { Grammar } from '@rasm/search/grammar';
import { SearchMatcher } from '@rasm/search/matcher';
import { ExtensionError } from '@rasm/web-extension/errors';
import { listen } from '@rasm/web-extension/listen';
import type { AppHotkey } from '@tanstack/hotkeys';
import { Array, Effect, Function, Queue, Record, Schema, Stream, Struct, UndefinedOr } from 'effect';
import type messages from '#/_locales/en/messages.json';
import { RecentTabs } from '#/recent-tabs';

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    interface Document {
        readonly featurePolicy: { readonly allowsFeature: (feature: string) => boolean };
    }
}

const OpenTab = Schema.Struct({
    ...Struct.Record(['id', 'windowId', 'index', 'copies'], Schema.Int),
    ...Struct.Record(['pinned', 'audible', 'muted', 'asleep', 'active', 'isInOtherWindow'], Schema.Boolean),
    splitViewId: Schema.optionalKey(Schema.Int),
    group: Schema.optionalKey(Schema.Struct({ id: Schema.Int, title: Schema.String, color: Schema.String })),
});

const isSplittable = (tab: typeof OpenTab.Type, host: typeof OpenTab.Type): boolean => host.id !== tab.id && host.splitViewId === undefined && tab.splitViewId === undefined && host.windowId === tab.windowId && host.pinned === tab.pinned && host.group?.id === tab.group?.id;

const onTab =
    (run: (tab: typeof OpenTab.Type, url: string) => Promise<unknown>, isAvailable: (tab: typeof OpenTab.Type) => boolean = Function.constTrue) =>
    ({ tab, url }: SwitcherEntry) =>
        tab !== undefined && isAvailable(tab) ? () => run(tab, url) : undefined;

const control = <const Key extends string>(key: Key) => ({ default: `Control+${key}`, alternates: [`Control+Alt+${key}`] }) as const;

const actions = {
    open: {
        hotkey: 'Enter',
        label: (tab) => (tab === undefined ? 'action_restore' : 'action_switch'),
        select:
            ({ key, tab }) =>
            () =>
                tab === undefined ? browser.sessions.restore(key) : RecentTabs.activate(tab),
    },
    unsplit: { hotkey: 'Alt+Enter', label: () => 'action_unsplit', select: ({ tab }) => UndefinedOr.map(tab?.splitViewId, (id) => () => browser.tabs.unsplit(id)) },
    split: { hotkey: 'Alt+Enter', label: () => 'action_split', select: ({ tab }, host) => (tab !== undefined && host !== undefined && isSplittable(tab, host) ? () => browser.tabs.move(tab.id, { index: host.index + Number(tab.index > host.index) }).then(() => browser.tabs.createSplit([host.id, tab.id])) : undefined) },
    mute: { hotkey: control('M'), label: (tab) => (tab?.muted === true ? 'action_unmute' : 'action_mute'), select: onTab(({ id, muted }) => browser.tabs.update(id, { muted: !muted })) },
    pin: { hotkey: control('P'), label: (tab) => (tab?.pinned === true ? 'action_unpin' : 'action_pin'), select: onTab(({ id, pinned }) => browser.tabs.update(id, { pinned: !pinned })) },
    duplicate: { hotkey: control('D'), label: () => 'action_duplicate', select: onTab(({ windowId, index, pinned }, url) => browser.tabs.create({ url, windowId, index: index + 1, pinned, active: false })) },
    discard: {
        hotkey: control('S'),
        label: () => 'action_sleep',
        select: onTab(
            ({ id }) => browser.tabs.discard(id),
            ({ active, asleep }) => !(active || asleep),
        ),
    },
    copy: {
        hotkey: 'Mod+C',
        label: () => 'action_copy_url',
        select:
            ({ url }) =>
            () =>
                document.featurePolicy.allowsFeature('clipboard-write') ? navigator.clipboard.writeText(url) : Promise.reject(new DOMException('This page keeps the clipboard from its frames', 'NotAllowedError')),
    },
    close: { hotkey: { default: 'Control+Shift+Backspace', mac: 'Control+W', alternates: ['Control+W', 'Control+Alt+W', 'Control+Alt+Shift+Backspace'] }, label: () => 'action_close', select: onTab(({ id }) => browser.tabs.remove(id)) },
} as const satisfies Record<string, { readonly hotkey: AppHotkey['hotkey']; readonly label: (tab: SwitcherEntry['tab']) => keyof typeof messages; readonly select: (entry: SwitcherEntry, host?: typeof OpenTab.Type) => (() => Promise<unknown>) | undefined }>;

class SwitcherEntry extends Schema.Opaque<SwitcherEntry>()(Schema.Struct({ ...Struct.Record(['key', 'title', 'url', 'host', 'path'], Schema.String), tab: Schema.optionalKey(OpenTab) })) {
    static readonly Action = Schema.Literals(Struct.keys(actions));
    static readonly hotkeys = Record.map(actions, ({ hotkey }) => hotkey);

    static readonly List = Schema.Struct({ open: Schema.Array(SwitcherEntry), closed: Schema.Array(SwitcherEntry) });

    static readonly keyOf = (tabId: number): string => `tab:${tabId}`;

    // --- [READING]

    static readonly query = ExtensionError.call('open and closed tabs', () => Promise.all([browser.tabs.query({ windowType: 'normal' }), browser.tabGroups.query({}), ...getSessionApis().map((api) => api.getRecentlyClosed())]));

    static readonly changes = Stream.callback<void>(
        (queue) => {
            const { onActivated, onAttached, onCreated, onDetached, onMoved, onRemoved, onReplaced, onUpdated } = browser.tabs;
            const events: readonly Parameters<typeof listen<[], [], never, never>>[0][] = [onActivated, onAttached, onCreated, onDetached, onMoved, onRemoved, onReplaced, onUpdated, browser.tabGroups.onUpdated, ...getSessionApis().map(({ onChanged }) => onChanged)];
            return Effect.forEach(events, (event) => listen(event, () => Queue.offer(queue, undefined)), { discard: true });
        },
        { bufferSize: 1, strategy: 'sliding' },
    );

    static readonly list = ([tabs, groups, closed = []]: Effect.Success<typeof SwitcherEntry.query>, hostTabId: number, recent: RecentTabs) => {
        const host = tabs.find(({ id }) => id === hostTabId);
        const groupsById = new Map(groups.map(({ id, title = '', color }) => [id, { id, title, color }]));
        const sameAddress = Map.groupBy(tabs, getAddress);
        return {
            open: recent.order(tabs, hostTabId).flatMap((tab): readonly SwitcherEntry[] => {
                const { id, windowId, index, pinned, audible = false, mutedInfo, discarded, frozen, active, splitViewId } = tab;
                const page = getPage(tab);
                const group = groupsById.get(tab.groupId);
                const copies = page.url === '' ? 1 : (sameAddress.get(page.url)?.length ?? 1);
                const traits = { windowId, index, copies, pinned, audible, muted: mutedInfo?.muted === true, asleep: discarded || frozen, active, isInOtherWindow: windowId !== host?.windowId };
                return id === undefined ? [] : [{ key: SwitcherEntry.keyOf(id), ...page, tab: { id, ...traits, ...(splitViewId !== undefined && splitViewId !== browser.tabs.SPLIT_VIEW_ID_NONE && { splitViewId }), ...(group && { group }) } }];
            }),
            closed: closed.flatMap(({ tab, window }) => [...Array.fromNullishOr(tab), ...(window?.tabs ?? [])]).flatMap((tab): readonly SwitcherEntry[] => (tab.sessionId === undefined ? [] : [{ key: tab.sessionId, ...getPage(tab) }])),
        };
    };

    static readonly search = ({ open, closed }: typeof SwitcherEntry.List.Type, query: string) => {
        const parsed = grammar.parse(query);
        return rank(parsed.scopes.includes('closed') ? closed : open, parsed);
    };

    // --- [ACTIONS]

    static readonly actions = (entry: SwitcherEntry, translate: (key: keyof typeof messages) => string, host?: SwitcherEntry) =>
        SwitcherEntry.Action.literals.flatMap((value) => {
            const { select, label } = actions[value];
            return select(entry, host?.tab) === undefined ? [] : [{ value, label: translate(label(entry.tab)) }];
        });

    static readonly perform = (entry: SwitcherEntry, action: typeof SwitcherEntry.Action.Type, host?: SwitcherEntry): Effect.Effect<unknown, ExtensionError> => UndefinedOr.match(actions[action].select(entry, host?.tab), { onUndefined: () => Effect.void, onDefined: (run) => ExtensionError.call<unknown>(action, run) });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

const getSessionApis = () => Array.fromNullishOr(browser.sessions);

const getAddress = ({ url, pendingUrl }: Pick<chrome.tabs.Tab, 'url' | 'pendingUrl'>): string => [url, pendingUrl].find(Boolean) ?? '';

const getPage = (tab: chrome.tabs.Tab) => {
    const url = getAddress(tab);
    const { hostname, protocol, pathname, search } = URL.parse(url) ?? { hostname: '', protocol: '', pathname: '', search: '' };
    return { title: tab.title ?? url, url, host: hostname === '' ? protocol.slice(0, -1) : hostname, path: `${pathname}${search}` };
};

// --- [SEARCH]

const FIELDS = {
    title: { aliases: ['t'], value: ({ title }: SwitcherEntry) => title, weight: 3 },
    host: { aliases: ['h', 'site', 'domain'], value: ({ host }: SwitcherEntry) => host, weight: 2 },
    group: { aliases: ['g'], value: ({ tab }: SwitcherEntry) => tab?.group?.title ?? '', weight: 1.5 },
    path: { aliases: ['u', 'url'], value: ({ path }: SwitcherEntry) => path, weight: 1, initials: false },
} as const;

const grammar = new Grammar({
    scopes: {
        window: { tokens: ['/w'], matches: ({ tab }: SwitcherEntry) => tab?.isInOtherWindow === false },
        audio: { tokens: ['/a'], matches: ({ tab }: SwitcherEntry) => tab?.audible === true || tab?.muted === true },
        pinned: { tokens: ['/p'], matches: ({ tab }: SwitcherEntry) => tab?.pinned === true },
        grouped: { tokens: ['/g'], matches: ({ tab }: SwitcherEntry) => tab?.group !== undefined },
        duplicates: { tokens: ['/dup'], matches: ({ tab }: SwitcherEntry) => tab !== undefined && tab.copies > 1 },
        asleep: { tokens: ['/z'], matches: ({ tab }: SwitcherEntry) => tab?.asleep === true },
        closed: { tokens: ['/c'], matches: ({ tab }: SwitcherEntry) => tab === undefined },
    },
    fields: FIELDS,
});

const rank = SearchMatcher.default.rank({ fields: FIELDS, grammar });

// --- [EXPORTS] -------------------------------------------------------------------------

export { SwitcherEntry };
