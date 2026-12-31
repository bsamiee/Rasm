import { ExtensionError } from '@rasm/web-extension/errors';
import { ExtensionStorage } from '@rasm/web-extension/storage';
import { Effect, Option, Schema } from 'effect';
import type { Destination } from '#/bar/destination';

// --- [VALUES] --------------------------------------------------------------------------

const NEW_TAB = 'chrome://newtab/';
const OWN = browser.runtime.getURL('');
const BAR = `${OWN}bar/page.html`;
const REPLACEMENT = `${BAR}#new-tab`;

const options = new ExtensionStorage({ area: 'sync', schema: Schema.Struct({ placement: Schema.Literals(['end', 'beside']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('end' as const))) }) });

// --- [TYPES] ---------------------------------------------------------------------------

type Origin = chrome.tabs.Tab & { readonly id: number };

// --- [OPERATIONS] ----------------------------------------------------------------------

const isBar = (url: string | undefined) => url === BAR || url === REPLACEMENT;
const origin = (tab: Option.Option<chrome.tabs.Tab>) => Option.filter(tab, (current): current is Origin => current.id !== undefined);

const activate = ({ tabId, windowId }: Pick<typeof Destination.cases.Tab.Type, 'tabId' | 'windowId'>) => ExtensionError.call('tab activation', () => Promise.all([browser.tabs.update(tabId, { active: true }), browser.windows.update(windowId, { focused: true })])).pipe(Effect.asVoid);
const navigate = (id: number, url: string) => ExtensionError.call('navigate', () => browser.tabs.update(id, { url }));
const dismiss = (id: number, url: string) => (url === REPLACEMENT ? Effect.asVoid(navigate(id, NEW_TAB)) : ExtensionError.call('dismiss bar', () => browser.tabs.remove(id)));

const findWindow = ({ windowId, incognito }: Origin) =>
    ExtensionError.call('window', () => browser.windows.get(windowId)).pipe(
        Effect.filterOrElse(
            ({ type }) => type === 'normal',
            () => ExtensionError.call('normal window', () => browser.windows.getLastFocused({ windowTypes: ['normal'] })),
        ),
        Effect.map((window) => (window.type === 'normal' && window.incognito === incognito ? window.id : undefined)),
        Effect.orElseSucceed(() => undefined),
    );

const create = Effect.fnUntraced(function* (source: Origin, { url, tabId, placement, active = true }: Pick<chrome.tabs.CreateProperties, 'url' | 'active'> & Pick<chrome.windows.CreateData, 'tabId'> & { readonly placement: typeof options.schema.Type.placement | 'window' }) {
    const windowId = placement === 'window' ? undefined : yield* findWindow(source);
    const createIn = Effect.fnUntraced(function* (target: number) {
        const anchor = placement === 'beside' && source.windowId === target ? yield* ExtensionError.call('current tab', () => browser.tabs.get(source.id)).pipe(Effect.orElseSucceed(() => undefined)) : undefined;
        const adjacent = anchor?.windowId === target ? anchor : undefined;
        const openerTabId = adjacent?.url === BAR ? adjacent.openerTabId : adjacent?.id;
        const tab = yield* ExtensionError.call('new tab', () => browser.tabs.create({ windowId: target, active, url, openerTabId, ...(adjacent !== undefined && { index: adjacent.index + 1 }) }));
        const { id } = tab;
        yield* adjacent !== undefined && adjacent.groupId >= 0 && id !== undefined ? ExtensionError.call('tab group', () => browser.tabs.group({ tabIds: id, groupId: adjacent.groupId })).pipe(Effect.ignoreCause({ log: 'Warn' })) : Effect.void;
        yield* active && target !== source.windowId ? ExtensionError.call('focus window', () => browser.windows.update(target, { focused: true })) : Effect.void;
        return tab;
    });
    return yield* windowId === undefined ? ExtensionError.call('new window', () => browser.windows.create({ url, tabId, incognito: source.incognito, focused: active })).pipe(Effect.map((window) => window?.tabs?.[0])) : createIn(windowId);
});

const open = Effect.fnUntraced(function* (source: Origin, { destination, disposition }: { readonly destination: typeof Destination.Type; readonly disposition: typeof Destination.Disposition.Type }, surface: { readonly isEmbedded: boolean; readonly dismiss: Effect.Effect<void, ExtensionError> }) {
    const reuse = !surface.isEmbedded && disposition === 'foreground' && destination._tag !== 'Tab';
    const address = destination._tag === 'Address' ? destination.url : undefined;
    const url = destination._tag === 'Search' ? 'about:blank' : address;
    const search = (text: string, tabId: number) => ExtensionError.call('search', () => browser.search.query({ text, tabId }));
    const fill = Effect.gen(function* () {
        const { placement } = yield* options.get;
        const moveToEnd = ExtensionError.call('tab placement', () => browser.tabs.move(source.id, { index: -1 }));
        const leaveGroup = source.groupId >= 0 ? ExtensionError.call('leave group', () => browser.tabs.ungroup(source.id)) : Effect.void;
        yield* location.href === BAR && placement === 'end' ? Effect.andThen(leaveGroup, moveToEnd) : Effect.void;
        yield* destination._tag === 'Search' ? search(destination.text, source.id) : navigate(source.id, url ?? NEW_TAB);
    });
    const launch = Effect.gen(function* () {
        const placement = disposition === 'window' ? 'window' : (yield* options.get).placement;
        const created = yield* create(source, { placement, active: false, ...(destination._tag === 'Tab' ? { tabId: destination.tabId } : { url }) });
        const tab = yield* Effect.fromOption(origin(Option.fromUndefinedOr(created)));
        yield* destination._tag === 'Search' ? search(destination.text, tab.id) : Effect.void;
        yield* disposition === 'background' ? Effect.void : activate({ tabId: tab.id, windowId: tab.windowId });
    });
    const elsewhere = destination._tag === 'Tab' && disposition !== 'window' ? activate(destination) : launch;
    yield* reuse ? fill : Effect.andThen(elsewhere, surface.dismiss);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Navigation = {
    options,
    origin,
    isBar,
    isOwn: (url: string) => url.startsWith(OWN),
    toggle: (current: Option.Option<Origin>, draw: (id: number, src: string) => Effect.Effect<boolean>) =>
        Option.match(current, {
            onNone: () => ExtensionError.call('bar tab', () => browser.tabs.create({ url: BAR })),
            onSome: Effect.fnUntraced(function* (tab: Origin) {
                const url = tab.pendingUrl ?? tab.url;
                const overlay = Effect.flatMap(draw(tab.id, BAR), (drawn) => (drawn ? Effect.void : Effect.asVoid(create(tab, { url: BAR, placement: 'beside' }))));
                const replace = url === NEW_TAB ? navigate(tab.id, REPLACEMENT) : overlay;
                yield* url !== undefined && isBar(url) ? dismiss(tab.id, url) : replace;
            }),
        }),
    open,
    dismiss,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Navigation };
