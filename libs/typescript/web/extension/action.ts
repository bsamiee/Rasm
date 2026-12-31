import { Data, Effect, Match, Predicate, Queue, Stream, UndefinedOr } from 'effect';
import { ExtensionError } from '#/errors';
import { listen } from '#/listen';

// --- [TYPES] ---------------------------------------------------------------------------

class ExtensionAction extends Data.Class<{
    readonly badge?: string | { readonly count: number; readonly limit?: number };
    readonly colors?: Readonly<Record<'background' | 'text', chrome.action.BadgeColorDetails['color']>>;
    readonly title?: string;
    readonly icon?: chrome.action.TabIconDetails & { readonly tabId?: never };
    readonly opens?: Data.TaggedEnum<{ readonly Click: object; readonly Popup: { readonly path: string }; readonly SidePanel: { readonly path: string } }>;
    readonly enabled?: boolean;
}> {
    static readonly isPinned = Stream.callback<boolean, ExtensionError>((queue) => {
        const read = ExtensionError.call('toolbar settings', () => browser.action.getUserSettings(), { _tag: 'Unreadable' }).pipe(Effect.flatMap(({ isOnToolbar }) => Queue.offer(queue, isOnToolbar)));
        return Effect.andThen(
            listen(browser.action.onUserSettingsChanged, ({ isOnToolbar }) => (isOnToolbar === undefined ? read : Queue.offer(queue, isOnToolbar))),
            read,
        );
    }).pipe(Stream.changes);

    static readonly openPopup = (path: string, { id, windowId }: Pick<chrome.tabs.Tab, 'id' | 'windowId'>) => ExtensionError.call('popup', () => browser.action.setPopup({ ...(id !== undefined && { tabId: id }), popup: path }).then(() => browser.action.openPopup({ windowId })));

    show(tabId?: number) {
        const { action } = browser;
        const target = tabId === undefined ? {} : { tabId };
        const openPopup = (popup: string) => {
            const panel = 'sidePanel' in browser ? browser.sidePanel : undefined;
            return Promise.all([action.setPopup({ ...target, popup }), tabId === undefined ? panel?.setPanelBehavior({ openPanelOnActionClick: false }) : panel?.setOptions({ tabId, enabled: false })]);
        };
        return ExtensionError.call('toolbar action', () =>
            Promise.all([
                UndefinedOr.map(this.badge, (badge) => action.setBadgeText({ ...target, text: Predicate.isString(badge) ? badge : countText(badge) })),
                UndefinedOr.map(this.colors, ({ background, text }) => Promise.all([action.setBadgeBackgroundColor({ ...target, color: background }), action.setBadgeTextColor({ ...target, color: text })])),
                UndefinedOr.map(this.title, (title) => action.setTitle({ ...target, title })),
                UndefinedOr.map(this.icon, (icon) => action.setIcon({ ...target, ...icon })),
                UndefinedOr.map(this.enabled, (enabled) => action[enabled ? 'enable' : 'disable'](tabId)),
                UndefinedOr.map(this.opens, (opens) =>
                    Match.valueTags(opens, { Click: () => openPopup(''), Popup: ({ path }) => openPopup(path), SidePanel: ({ path }) => Promise.all([browser.sidePanel.setOptions({ ...target, path, enabled: true }), browser.sidePanel.setPanelBehavior({ openPanelOnActionClick: true })]) }),
                ),
            ]),
        ).pipe(Effect.asVoid);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const countText = ({ count, limit = 999 }: Exclude<ExtensionAction['badge'], string | undefined>): string => (count === 0 ? '' : `${Math.min(count, limit).toLocaleString(browser.i18n.getUILanguage())}${count > limit ? '+' : ''}`);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionAction };
