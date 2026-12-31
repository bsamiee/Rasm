import { ExtensionError } from '@rasm/web-extension/errors';
import { Effect, Option, Schema, String, Struct } from 'effect';
import { parse } from 'tldts-icann';
import { optionPlacement } from '#/options/placement';

// --- [VALUES] --------------------------------------------------------------------------

const LITERAL_HOST = /^(?:\d{1,3}(?:\.\d{1,3}){3}|\[[\d.:a-f]+\]|(?:[^\s.\/:]+\.)*localhost)(?=[#\/:?]|$)/iv;
const SCHEME = /^(?:(?:about|view-source):|[a-z][\d+\-.a-z]*:\/\/)/iv;

// --- [TYPES] ---------------------------------------------------------------------------

const Disposition = Schema.Literals(['foreground', 'background', 'window', 'current']);
const Origin = Schema.Struct({ ...Struct.Record(['id', 'windowId'], Schema.Int), incognito: Schema.Boolean });
const Cases = Schema.TaggedUnion({ Blank: {}, Address: { url: Schema.String }, Search: { text: Schema.String }, Tab: { tabId: Schema.Int, windowId: Schema.Int } });

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

const readHost = (text: string) => {
    const isLiteral = LITERAL_HOST.test(text);
    return Option.fromNullOr(URL.parse(`${isLiteral ? 'http' : 'https'}://${text}`)).pipe(
        Option.filter(({ hostname, port, username, password }) => username === '' && password === '' && (isLiteral || ((hostname.includes('.') || port !== '') && hostname.split('.').every(String.isNonEmpty) && !/^[\d.]+$/v.test(hostname)))),
        Option.map(({ hostname, href, port }) => ({ address: Cases.cases.Address.make({ url: href }), isLikely: isLiteral || port !== '' || text.includes('/') || parse(hostname, { extractHostname: false }).isIcann === true })),
    );
};

const read = (typed: string): readonly (typeof Cases.Type)[] => {
    const text = typed.trim();
    const search = Cases.cases.Search.make({ text });
    const stated = SCHEME.test(text) ? Option.map(Option.fromNullOr(URL.parse(text)), ({ href }) => Cases.cases.Address.make({ url: href })) : Option.none();
    const hosted = /\s/v.test(text) ? Option.none() : readHost(text);
    return text === '' ? [Cases.cases.Blank.make({})] : Option.match(stated, { onSome: (address) => [address], onNone: () => Option.match(hosted, { onNone: () => [search], onSome: ({ address, isLikely }) => (isLikely ? [address, search] : [search, address]) }) });
};

// --- [OPENING]

const findWindow = ({ windowId }: typeof Origin.Type) =>
    ExtensionError.call('window', () => browser.windows.get(windowId)).pipe(
        Effect.filterOrElse(
            ({ type }) => type === 'normal',
            () => ExtensionError.call('normal window', () => browser.windows.getLastFocused({ windowTypes: ['normal'] })),
        ),
        Effect.map(({ id, type }) => (type === 'normal' ? Option.fromUndefinedOr(id) : Option.none())),
        Effect.orElseSucceed(() => Option.none<number>()),
    );

const activate = ({ tabId, windowId }: Pick<typeof Cases.cases.Tab.Type, 'tabId' | 'windowId'>) => ExtensionError.call('tab activation', () => Promise.all([browser.tabs.update(tabId, { active: true }), browser.windows.update(windowId, { focused: true })]));

const open = Effect.fnUntraced(function* (destination: typeof Cases.Type, disposition: typeof Disposition.Type, origin: typeof Origin.Type) {
    const url = Cases.match(destination, { Blank: () => undefined, Address: (address) => address.url, Search: () => 'about:blank', Tab: () => undefined });
    const search = (text: string, tabId: number) => ExtensionError.call('search', () => browser.search.query({ text, tabId }));
    const fill = (tab: chrome.tabs.Tab | undefined) => (destination._tag === 'Search' && tab?.id !== undefined ? search(destination.text, tab.id) : Effect.void);
    const show = (tab: chrome.tabs.Tab | undefined) => (tab?.id === undefined ? Effect.void : activate({ tabId: tab.id, windowId: tab.windowId }));
    const createWindow = Effect.map(
        ExtensionError.call('new window', () => browser.windows.create({ ...(destination._tag === 'Tab' && { tabId: destination.tabId }), ...(url !== undefined && { url }), incognito: origin.incognito, focused: false })),
        (window) => window?.tabs?.[0],
    );
    const createTabIn = Effect.fnUntraced(function* (windowId: number) {
        const { placement } = yield* optionPlacement.get;
        const anchor = placement === 'beside' && windowId === origin.windowId ? yield* ExtensionError.call('current tab', () => browser.tabs.get(origin.id)).pipe(Effect.orElseSucceed(() => undefined)) : undefined;
        const beside = anchor?.windowId === windowId ? anchor : undefined;
        const tab = yield* ExtensionError.call('new tab', () => browser.tabs.create({ windowId, active: false, ...(url !== undefined && { url }), ...(beside !== undefined && { index: beside.index + 1, openerTabId: origin.id }) }));
        const { id } = tab;
        yield* beside !== undefined && beside.groupId >= 0 && id !== undefined ? ExtensionError.call('tab group', () => browser.tabs.group({ tabIds: id, groupId: beside.groupId })).pipe(Effect.ignoreCause({ log: 'Warn' })) : Effect.void;
        return tab;
    });
    const openTab = Effect.flatMap(findWindow(origin), Option.match({ onNone: () => createWindow, onSome: createTabIn })).pipe(Effect.tap(fill));
    const openWindow = Effect.tap(createWindow, fill);
    const openHere = Cases.match(destination, {
        Blank: () => ExtensionError.call('new tab page', () => browser.tabs.update(origin.id, { url: 'chrome://newtab/' })),
        Address: (address) => ExtensionError.call('address', () => browser.tabs.update(origin.id, { url: address.url })),
        Search: ({ text }) => search(text, origin.id),
        Tab: () => Effect.void,
    });
    return yield* destination._tag === 'Tab' && disposition !== 'window' ? activate(destination) : { foreground: Effect.flatMap(openTab, show), background: openTab, window: Effect.flatMap(openWindow, show), current: openHere }[disposition];
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Destination = Object.assign(Cases, { Disposition, Origin, read, open });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Destination };
