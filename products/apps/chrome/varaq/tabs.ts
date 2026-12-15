import { ExtensionError } from '@rasm/web-extension/errors';
import { ExtensionEvents } from '@rasm/web-extension/events';
import { Storage } from '@rasm/web-extension/storage';
import { Array, Clock, Effect, Function, HashMap, MutableRef, Option, Record, Result, Schema, Semaphore, Stream } from 'effect';
import { Defaults } from '#/defaults';
import type { Message } from '#/message';
import { Rank } from '#/rank';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WEBSTORE_HOSTS = new Set(['chromewebstore.google.com']);
const VISITS_KEY = Defaults.storage.visits;

// --- [MODELS] --------------------------------------------------------------------------

const VisitsSchema = Schema.Record(Schema.String, Schema.Finite);

// --- [SERVICES] ------------------------------------------------------------------------

const visitLock = Semaphore.makeUnsafe(1);
const lineage = MutableRef.make(HashMap.empty<number, number>());

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = <A>(op: string, fn: () => Promise<A>) => ExtensionError.call(op, fn, { _tag: 'Unreadable' });
const readVisits = Storage.get('session', VISITS_KEY, VisitsSchema).pipe(Effect.map(Option.getOrElse(Record.empty<string, number>)));
const readTab = (tabId: number) => read('read tab', () => browser.tabs.get(tabId));
const allowedWeb = (parsed: URL): boolean => !WEBSTORE_HOSTS.has(parsed.hostname) && (parsed.hostname !== 'chrome.google.com' || !parsed.pathname.startsWith('/webstore'));
const INJECTABLE_PROTOCOLS: Record.ReadonlyRecord<string, (parsed: URL, fileAllowed: boolean) => boolean> = { 'http:': allowedWeb, 'https:': allowedWeb, 'file:': (_parsed, fileAllowed) => fileAllowed };
const withSessions = <A>(fallback: A, run: (sessions: typeof browser.sessions) => Effect.Effect<A, ExtensionError>) => Option.fromNullishOr(browser.sessions).pipe(Option.match({ onNone: () => Effect.succeed(fallback), onSome: (sessions) => run(sessions).pipe(Effect.orElseSucceed(() => fallback)) }));

const updateTab = (tabId: number, label: string, patch: (tab: chrome.tabs.Tab) => chrome.tabs.UpdateProperties) =>
    readTab(tabId).pipe(
        Effect.flatMap((tab) => ExtensionError.call(label, () => browser.tabs.update(tabId, patch(tab)))),
        Effect.asVoid,
    );

const editVisits = (fn: (visits: Record.ReadonlyRecord<string, number>, now: number) => Record.ReadonlyRecord<string, number>) =>
    visitLock.withPermits(1)(Effect.all([readVisits, Clock.currentTimeMillis], { concurrency: 'unbounded' }).pipe(Effect.flatMap(([visits, now]) => Storage.set('session', { [VISITS_KEY]: fn(visits, now) }))));

const ACTION_HANDLERS = {
    close: (tabId: number) => ExtensionError.call('close tab', () => browser.tabs.remove(tabId)),
    mute: (tabId: number) => updateTab(tabId, 'toggle mute', (tab) => ({ muted: !(tab.mutedInfo?.muted === true) })),
    pin: (tabId: number) => updateTab(tabId, 'toggle pin', (tab) => ({ pinned: !tab.pinned })),
    duplicate: (tabId: number) =>
        readTab(tabId).pipe(
            Effect.flatMap((tab) => ExtensionError.call('duplicate tab', () => browser.tabs.create({ url: tab.url, index: tab.index + 1, windowId: tab.windowId, pinned: tab.pinned, active: false }))),
            Effect.asVoid,
        ),
    freeze: (tabId: number) => readTab(tabId).pipe(Effect.flatMap((tab) => (tab.active || tab.discarded || tab.frozen ? Effect.void : ExtensionError.call('discard tab', () => browser.tabs.discard(tabId)).pipe(Effect.asVoid)))),
    split: Effect.fn('Tabs.splitWith')((targetTabId: number, hostTabId: number) =>
        read('split view tabs', () => Promise.all([browser.tabs.get(hostTabId), browser.tabs.get(targetTabId)])).pipe(
            Effect.map(Option.liftPredicate(([host, target]) => host.id !== target.id && (['windowId', 'pinned', 'groupId'] as const).every((key) => host[key] === target[key]) && [host, target].every(({ splitViewId }) => splitViewId === browser.tabs.SPLIT_VIEW_ID_NONE))),
            Effect.map(Option.map(([host, target]) => ExtensionError.call('split view arrange', () => browser.tabs.move(targetTabId, { index: host.index + Number(target.index > host.index) })).pipe(Effect.andThen(ExtensionError.call('create split view', () => browser.tabs.createSplit([hostTabId, targetTabId])))))),
            Effect.flatMap(Effect.transposeOption),
            Effect.asVoid,
        ),
    ),
    unsplit: (tabId: number) => readTab(tabId).pipe(Effect.flatMap(({ splitViewId }) => (splitViewId === undefined || splitViewId === browser.tabs.SPLIT_VIEW_ID_NONE ? Effect.void : ExtensionError.call('unsplit view', () => browser.tabs.unsplit(splitViewId))))),
} as const satisfies Record<typeof Message.ActionKind.Type, (tabId: number, hostTabId: number) => Effect.Effect<void, ExtensionError>>;

// --- [COMPOSITION] ---------------------------------------------------------------------

const Tabs = {
    isInjectableUrl: (url: string | undefined, fileAllowed: boolean): boolean => Option.fromNullishOr(URL.parse(url ?? '')).pipe(Option.exists((parsed) => Record.get(INJECTABLE_PROTOCOLS, parsed.protocol).pipe(Option.exists((check) => check(parsed, fileAllowed))))),
    recordVisit: (tabId: number) => editVisits((visits, now) => ({ ...visits, [`${tabId}`]: now })),
    removeVisit: (tabId: number) => editVisits((visits) => Record.remove(visits, `${tabId}`)),
    replaceVisit: (addedTabId: number, removedTabId: number) => editVisits((visits) => Record.get(visits, `${removedTabId}`).pipe(Option.match({ onNone: () => Record.remove(visits, `${removedTabId}`), onSome: (visitedAt) => ({ ...Record.remove(visits, `${removedTabId}`), [`${addedTabId}`]: visitedAt }) }))),
    trackReplacements: Effect.all(
        [
            ExtensionEvents.listen(browser.tabs.onReplaced, (addedTabId, removedTabId) => {
                MutableRef.update(lineage, (links) =>
                    links.pipe(
                        HashMap.map((to) => (to === removedTabId ? addedTabId : to)),
                        HashMap.set(removedTabId, addedTabId),
                    ),
                );
            }),
            ExtensionEvents.listen(browser.tabs.onRemoved, (tabId) => {
                MutableRef.update(
                    lineage,
                    HashMap.filter((to) => to !== tabId),
                );
            }),
        ],
        { discard: true },
    ),
    snapshot: Effect.fn('Tabs.snapshot')(function* (hostTabId: number) {
        const [rawTabs, rawGroups, visits, rawSessions] = yield* Effect.all(
            [
                read('open tabs', () => browser.tabs.query({ windowType: 'normal' })),
                read('tab groups', () => browser.tabGroups.query({})).pipe(Effect.orElseSucceed(Array.empty<chrome.tabGroups.TabGroup>)),
                readVisits.pipe(Effect.orElseSucceed(Record.empty<string, number>)),
                withSessions(Array.empty<chrome.sessions.Session>(), (sessions) => read('recently closed', () => sessions.getRecentlyClosed({ maxResults: 25 }))),
            ],
            { concurrency: 'unbounded' },
        );
        const groups = new Map(rawGroups.map((group) => [group.id, group] as const));
        const normalized = Array.filterMap(rawTabs, ({ id, windowId, index, title, url, pendingUrl, pinned, audible, mutedInfo, discarded, frozen, active, groupId, splitViewId, lastAccessed }) =>
            Result.fromNullishOr(id, Function.constVoid).pipe(
                Result.map((tabId) => {
                    const resolvedUrl = [url, pendingUrl].find((candidate) => candidate !== undefined && candidate.length > 0) ?? '';
                    const group = groups.get(groupId);
                    const flags = { pinned, audible: audible === true, muted: mutedInfo?.muted === true, asleep: discarded || frozen, active, groupId, groupTitle: group?.title ?? '', ...(group !== undefined && { groupColor: group.color }) };
                    return { id: tabId, windowId, index, title: title ?? resolvedUrl, url: resolvedUrl, ...Rank.parseUrl(resolvedUrl), ...flags, splitViewId: splitViewId ?? browser.tabs.SPLIT_VIEW_ID_NONE, lastAccessed };
                }),
            ),
        );
        const closed = Array.filterMap(rawSessions, ({ tab, lastModified }) => (tab?.sessionId === undefined ? Result.failVoid : Result.succeed({ sessionId: tab.sessionId, title: tab.title ?? tab.url ?? '', url: tab.url ?? '', ...Rank.parseUrl(tab.url ?? ''), lastModified })));
        const present = new Set(normalized.map(({ id }) => id));
        const replaced = Array.filterMap(lineage.pipe(MutableRef.get, HashMap.toEntries), ([removed, added]) => (present.has(added) ? Result.succeed(Rank.Replacement.make({ removed, added })) : Result.failVoid));
        return { tabs: Rank.recent(normalized, visits, hostTabId), closed, replaced };
    }),
    activate: (tabId: number, windowId: number) => ExtensionError.call('tab activation', () => Promise.all([browser.tabs.update(tabId, { active: true }), browser.windows.update(windowId, { focused: true })])).pipe(Effect.asVoid),
    restoreClosed: (sessionId: string) => withSessions(undefined, (sessions) => ExtensionError.call('restore closed tab', () => sessions.restore(sessionId)).pipe(Effect.asVoid)),
    perform: ({ kind, tabId }: typeof Message.ViewOut.cases.Action.Type, hostTabId: number): Effect.Effect<void, ExtensionError> => ACTION_HANDLERS[kind](tabId, hostTabId),
    changes: Stream.mergeAll(
        [
            ...[browser.tabs.onCreated, browser.tabs.onUpdated, browser.tabs.onRemoved, browser.tabs.onReplaced, browser.tabs.onMoved, browser.tabs.onAttached, browser.tabs.onDetached, browser.tabs.onActivated, browser.tabGroups.onUpdated].map((event: chrome.events.Event<(...args: readonly unknown[]) => void>) =>
                ExtensionEvents.stream(event),
            ),
            ...Array.fromNullishOr(browser.sessions).map(({ onChanged }) => ExtensionEvents.stream(onChanged)),
        ],
        { concurrency: 'unbounded' },
    ).pipe(Stream.map(Function.constVoid), Stream.buffer({ capacity: 1, strategy: 'sliding' })),
    current: read('active tab', () => browser.tabs.query({ active: true, lastFocusedWindow: true, windowType: 'normal' })).pipe(Effect.map(Array.head)),
    stepTarget: (tabs: readonly (typeof Rank.Tab.Type)[], hostTabId: number, by: number): Option.Option<typeof Rank.Tab.Type> =>
        Array.match(tabs, { onEmpty: Option.none, onNonEmpty: (present) => Array.get(present, (((by > 0 && Array.headNonEmpty(present).id !== hostTabId ? by - 1 : by) % present.length) + present.length) % present.length) }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tabs };
