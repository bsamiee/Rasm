// --- [COMPOSITION] ---------------------------------------------------------------------

const UnpackedCalls = {
    activeTab: (windowId: number): Promise<number | undefined> => browser.tabs.query({ active: true, windowId }).then(([tab]) => tab?.id),
    allowsFileAccess: () => browser.extension.isAllowedFileSchemeAccess(),
    dispatchCommand: ({ command, windowId }: { readonly command: string; readonly windowId: number }) =>
        browser.tabs.query({ active: true, windowId }).then(([tab]) => {
            const dispatch: unknown = Reflect.get(browser.commands.onCommand, 'dispatch');
            return typeof dispatch === 'function' ? Promise.resolve<unknown>(Reflect.apply(dispatch, browser.commands.onCommand, [command, tab])) : Promise.reject(new TypeError('commands.onCommand offers no dispatch'));
        }),
    isDrawnAt: (ratio: number) => Math.abs(devicePixelRatio - ratio) < 0.01,
    openIncognito: (): Promise<boolean> => browser.windows.create({ incognito: true, url: 'about:blank' }).then(() => browser.runtime.getManifest().incognito === 'split'),
    pixelRatio: (): number => devicePixelRatio,
    readAction: (windowId: number) =>
        browser.tabs
            .query({ active: true, windowId })
            .then(([tab]) => ({ tabId: tab?.id }))
            .then((details) => Promise.all([browser.action.getBadgeText(details), browser.action.getTitle(details)]))
            .then(([badge, title]) => ({ badge, title })),
    readZoom: (tabId: number | undefined): Promise<number> => browser.tabs.getZoom(tabId),
    setZoom: ({ tabId, factor }: { readonly tabId: number | undefined; readonly factor: number }): Promise<void> => browser.tabs.setZoomSettings(tabId, { scope: 'per-tab' }).then(() => browser.tabs.setZoom(tabId, factor)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnpackedCalls };
