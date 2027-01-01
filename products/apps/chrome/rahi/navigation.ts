import { ExtensionError } from '@rasm/web-extension/errors';
import { ExtensionStorage } from '@rasm/web-extension/storage';
import { ShortcutRecording } from '@rasm/web-interaction/keyboard/recording';
import { Effect, Schema } from 'effect';
import type { Destination } from '#/bar/destination';

// --- [VALUES] --------------------------------------------------------------------------

const options = new ExtensionStorage({ area: 'sync', schema: Schema.Struct({ placement: Schema.Literals(['end', 'beside']).pipe(Schema.withDecodingDefaultKey(Effect.succeed('end' as const))), closeTab: ShortcutRecording.Value.pipe(Schema.withDecodingDefaultKey(Effect.succeed('Mod+Backspace' as const))) }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const target = ({ windowId, incognito }: chrome.tabs.Tab) =>
    ExtensionError.call('window', () => browser.windows.get(windowId)).pipe(
        Effect.filterOrElse(
            ({ type }) => type === 'normal',
            () => ExtensionError.call('normal window', () => browser.windows.getLastFocused({ windowTypes: ['normal'] })),
        ),
        Effect.flatMap((window) => Effect.fromNullishOr(window.type === 'normal' && window.incognito === incognito ? window.id : undefined)),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Navigation = {
    options,
    open: (originId: number, { destination, disposition }: { readonly destination: typeof Destination.Type; readonly disposition: typeof Destination.Disposition.Type }) =>
        destination._tag === 'Tab'
            ? ExtensionError.call('tab activation', () => Promise.all([browser.tabs.update(destination.tabId, { active: true }), browser.windows.update(destination.windowId, { focused: true })])).pipe(Effect.asVoid)
            : Effect.gen(function* () {
                  const [source, { placement }] = yield* Effect.all([ExtensionError.call('current tab', () => browser.tabs.get(originId)), options.get], { concurrency: 'unbounded' });
                  const windowId = yield* target(source);
                  const foreground = disposition === 'foreground';
                  const adjacent = placement === 'beside' && source.windowId === windowId;
                  const create = Effect.gen(function* () {
                      const url = destination._tag === 'Address' ? destination.url : undefined;
                      const tab = yield* ExtensionError.call('new tab', () => browser.tabs.create({ windowId, active: false, url, ...(adjacent && { index: source.index + 1, openerTabId: originId }) }));
                      const tabId = yield* Effect.fromNullishOr(tab.id);
                      yield* adjacent && source.groupId >= 0 ? ExtensionError.call('tab group', () => browser.tabs.group({ tabIds: tabId, groupId: source.groupId })).pipe(Effect.ignore({ log: 'Warn' })) : Effect.void;
                      yield* destination._tag === 'Search' ? ExtensionError.call('search', () => browser.search.query({ text: destination.text, tabId })) : Effect.void;
                      yield* foreground ? ExtensionError.call('show tab', () => browser.tabs.update(tabId, { active: true })) : Effect.void;
                      yield* foreground && windowId !== source.windowId ? ExtensionError.call('focus window', () => browser.windows.update(windowId, { focused: true })) : Effect.void;
                  });
                  yield* destination._tag === 'Search' && foreground && !adjacent && source.windowId === windowId ? ExtensionError.call('search', () => browser.search.query({ text: destination.text, disposition: browser.search.Disposition.NEW_TAB })) : create;
              }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Navigation };
