// --- [COMPOSITION] ---------------------------------------------------------------------

const UnpackedCalls = {
    allowsFileAccess: () => browser.extension.isAllowedFileSchemeAccess(),
    dispatchCommand: ({ command, windowId }: { readonly command: string; readonly windowId: number }) =>
        browser.tabs.query({ active: true, windowId }).then(([tab]) => {
            const dispatch: unknown = Reflect.get(browser.commands.onCommand, 'dispatch');
            return typeof dispatch === 'function' ? Promise.resolve<unknown>(Reflect.apply(dispatch, browser.commands.onCommand, [command, tab])) : Promise.reject(new TypeError('commands.onCommand offers no dispatch'));
        }),
    readAction: (windowId: number) =>
        browser.tabs
            .query({ active: true, windowId })
            .then(([tab]) => ({ tabId: tab?.id }))
            .then((details) => Promise.all([browser.action.getBadgeText(details), browser.action.getTitle(details)]))
            .then(([badge, title]) => ({ badge, title })),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnpackedCalls };
