import { ExtensionError } from '@rasm/web-extension/errors';
import { Array, Clock, Effect, Option, Record, Schema, Semaphore } from 'effect';
import { Defaults } from '#/defaults';
import type { Message } from '#/message';
import { Rank } from '#/rank';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WEBSTORE_HOSTS = new Set(['chromewebstore.google.com']);
const VISITS_KEY = Defaults.storage.visits;

// --- [MODELS] --------------------------------------------------------------------------

const VisitsSchema = Schema.Record(Schema.String, Schema.Finite);
const decodeVisits = Schema.decodeUnknownOption(VisitsSchema);

// --- [SERVICES] ------------------------------------------------------------------------

const visitLock = Semaphore.makeUnsafe(1);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readVisits = ExtensionError.call('tab visits read', () => browser.storage.session.get<Record.ReadonlyRecord<string, unknown>>(VISITS_KEY), { _tag: 'Unreadable' }).pipe(Effect.map((held) => Option.getOrElse(decodeVisits(held[VISITS_KEY]), Record.empty<string, number>)));

const splitWith = Effect.fn('Tabs.splitWith')(function* (hostTabId: number, targetTabId: number) {
    const [hostTab, targetTab] = yield* ExtensionError.call('split view tabs', () => Promise.all([browser.tabs.get(hostTabId), browser.tabs.get(targetTabId)]), { _tag: 'Unreadable' });
    const none = browser.tabs.SPLIT_VIEW_ID_NONE;
    const eligible = hostTab.id !== targetTab.id && hostTab.windowId === targetTab.windowId && hostTab.pinned === targetTab.pinned && hostTab.groupId === targetTab.groupId && hostTab.splitViewId === none && targetTab.splitViewId === none;
    const moveIndex = targetTab.index < hostTab.index ? hostTab.index : hostTab.index + 1;
    yield* eligible ? ExtensionError.call('split view arrange', () => browser.tabs.move(targetTabId, { index: moveIndex })).pipe(Effect.andThen(ExtensionError.call('create split view', () => browser.tabs.createSplit([hostTabId, targetTabId]))), Effect.asVoid) : Effect.void;
});

const unsplitTab = Effect.fn('Tabs.unsplitTab')(function* (tabId: number) {
    const tab = yield* ExtensionError.call('unsplit tab', () => browser.tabs.get(tabId), { _tag: 'Unreadable' });
    const splitId = tab.splitViewId;
    yield* splitId === undefined || splitId === browser.tabs.SPLIT_VIEW_ID_NONE ? Effect.void : ExtensionError.call('unsplit view', () => browser.tabs.unsplit(splitId));
});

const allowedWeb = (parsed: URL): boolean => !WEBSTORE_HOSTS.has(parsed.hostname) && !(parsed.hostname === 'chrome.google.com' && parsed.pathname.startsWith('/webstore'));

const INJECTABLE_PROTOCOLS: Record.ReadonlyRecord<string, (parsed: URL, fileAllowed: boolean) => boolean> = {
    'http:': allowedWeb,
    'https:': allowedWeb,
    'file:': (_parsed, fileAllowed) => fileAllowed,
};

const ACTION_HANDLERS = {
    close: (tabId: number) => ExtensionError.call('close tab', () => browser.tabs.remove(tabId)),
    mute: (tabId: number) =>
        ExtensionError.call('read tab mute', () => browser.tabs.get(tabId), { _tag: 'Unreadable' }).pipe(
            Effect.flatMap((tab) => ExtensionError.call('toggle mute', () => browser.tabs.update(tabId, { muted: !(tab.mutedInfo?.muted === true) }))),
            Effect.asVoid,
        ),
    pin: (tabId: number) =>
        ExtensionError.call('read tab pin', () => browser.tabs.get(tabId), { _tag: 'Unreadable' }).pipe(
            Effect.flatMap((tab) => ExtensionError.call('toggle pin', () => browser.tabs.update(tabId, { pinned: !tab.pinned }))),
            Effect.asVoid,
        ),
    duplicate: (tabId: number) => ExtensionError.call('duplicate tab', () => browser.tabs.duplicate(tabId)).pipe(Effect.asVoid),
    freeze: (tabId: number) => ExtensionError.call('read tab freeze', () => browser.tabs.get(tabId), { _tag: 'Unreadable' }).pipe(Effect.flatMap((tab) => (tab.active || tab.discarded || tab.frozen ? Effect.void : ExtensionError.call('discard tab', () => browser.tabs.discard(tabId)).pipe(Effect.asVoid)))),
    split: (tabId: number, hostTabId: number) => splitWith(hostTabId, tabId),
    unsplit: (tabId: number) => unsplitTab(tabId),
} as const satisfies Record<typeof Message.ActionKind.Type, (tabId: number, hostTabId: number) => Effect.Effect<void, ExtensionError>>;

// --- [COMPOSITION] ---------------------------------------------------------------------

const Tabs = {
    isInjectableUrl: (url: string | undefined, fileAllowed: boolean): boolean => Option.fromNullishOr(URL.parse(url ?? '')).pipe(Option.exists((parsed) => Record.get(INJECTABLE_PROTOCOLS, parsed.protocol).pipe(Option.exists((check) => check(parsed, fileAllowed))))),
    recordVisit: Effect.fn('Tabs.recordVisit')(function* (tabId: number) {
        yield* visitLock.withPermits(1)(
            Effect.gen(function* () {
                const [visits, now] = yield* Effect.all([readVisits, Clock.currentTimeMillis], { concurrency: 'unbounded' });
                yield* ExtensionError.call('tab visit write', () => browser.storage.session.set({ [VISITS_KEY]: { ...visits, [`${tabId}`]: now } }));
            }),
        );
    }),
    removeVisit: Effect.fn('Tabs.removeVisit')(function* (tabId: number) {
        yield* visitLock.withPermits(1)(
            Effect.gen(function* () {
                const visits = yield* readVisits;
                yield* ExtensionError.call('tab visit removal', () => browser.storage.session.set({ [VISITS_KEY]: Record.remove(visits, `${tabId}`) }));
            }),
        );
    }),
    snapshot: Effect.fn('Tabs.snapshot')(function* (hostTabId: number) {
        const [rawTabs, rawGroups, visits, rawSessions] = yield* Effect.all(
            [
                ExtensionError.call('open tabs', () => browser.tabs.query({ windowType: 'normal' }), { _tag: 'Unreadable' }),
                ExtensionError.call('tab groups', () => browser.tabGroups.query({}), { _tag: 'Unreadable' }).pipe(Effect.orElseSucceed(Array.empty<chrome.tabGroups.TabGroup>)),
                readVisits.pipe(Effect.orElseSucceed(Record.empty<string, number>)),
                Option.fromNullishOr(browser.sessions).pipe(
                    Option.match({
                        onNone: () => Effect.succeed(Array.empty<chrome.sessions.Session>()),
                        onSome: (sessions) => ExtensionError.call('recently closed', () => sessions.getRecentlyClosed({ maxResults: 25 }), { _tag: 'Unreadable' }).pipe(Effect.orElseSucceed(Array.empty<chrome.sessions.Session>)),
                    }),
                ),
            ],
            { concurrency: 'unbounded' },
        );
        const groups = new Map(rawGroups.map((group) => [group.id, group] as const));
        const normalized = Array.getSomes(
            rawTabs.map((tab) =>
                Option.fromUndefinedOr(tab.id).pipe(
                    Option.map((id) => {
                        const url = tab.url ?? '';
                        const { host, path } = Rank.parseUrl(url);
                        const group = groups.get(tab.groupId);
                        return Rank.Tab.make({
                            id,
                            windowId: tab.windowId,
                            index: tab.index,
                            title: tab.title ?? url,
                            url,
                            host,
                            path,
                            pinned: tab.pinned,
                            audible: tab.audible === true,
                            muted: tab.mutedInfo?.muted === true,
                            asleep: tab.discarded || tab.frozen,
                            active: tab.active,
                            groupId: tab.groupId,
                            groupTitle: group?.title ?? '',
                            ...(group === undefined ? {} : { groupColor: group.color }),
                            splitViewId: tab.splitViewId ?? browser.tabs.SPLIT_VIEW_ID_NONE,
                            lastAccessed: tab.lastAccessed,
                        });
                    }),
                ),
            ),
        );
        const closed = Array.getSomes(
            rawSessions.map((session) =>
                Option.all({ tab: Option.fromUndefinedOr(session.tab), sessionId: Option.fromUndefinedOr(session.tab?.sessionId) }).pipe(
                    Option.map(({ tab, sessionId }) => {
                        const url = tab.url ?? '';
                        const { host, path } = Rank.parseUrl(url);
                        return Rank.Closed.make({ sessionId, title: tab.title ?? url, url, host, path, lastModified: session.lastModified });
                    }),
                ),
            ),
        );
        return { tabs: Rank.recent(normalized, visits, hostTabId), closed };
    }),
    activate: (tabId: number, windowId: number) => ExtensionError.call('tab activation', () => Promise.all([browser.tabs.update(tabId, { active: true }), browser.windows.update(windowId, { focused: true })])).pipe(Effect.asVoid),
    restoreClosed: (sessionId: string) =>
        Option.fromNullishOr(browser.sessions).pipe(
            Option.map((sessions) => ExtensionError.call('restore closed tab', () => sessions.restore(sessionId)).pipe(Effect.asVoid)),
            Effect.transposeOption,
            Effect.asVoid,
        ),
    perform: ({ kind, tabId }: typeof Message.ViewOut.cases.Action.Type, hostTabId: number): Effect.Effect<void, ExtensionError> => ACTION_HANDLERS[kind](tabId, hostTabId),
    current: Effect.map(
        ExtensionError.call('active tab', () => browser.tabs.query({ active: true, lastFocusedWindow: true, windowType: 'normal' }), { _tag: 'Unreadable' }),
        Array.head,
    ),
    stepTarget: (tabs: readonly (typeof Rank.Tab.Type)[], hostTabId: number, by: number): Option.Option<typeof Rank.Tab.Type> =>
        Array.match(tabs, {
            onEmpty: Option.none,
            onNonEmpty: (present) => {
                const offset = by > 0 && Array.headNonEmpty(present).id !== hostTabId ? by - 1 : by;
                return Array.get(present, ((offset % present.length) + present.length) % present.length);
            },
        }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tabs };
