import { Effect, Predicate } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const locale = () => ({ lang: browser.i18n.getUILanguage(), dir: browser.i18n.getMessage('@@bidi_dir') });

// --- [COMPOSITION] ---------------------------------------------------------------------

const WebExtension = {
    host: (zoom: number) => ({
        resolveShadowRoot: (element: Element) => (element instanceof HTMLElement ? browser.dom.openOrClosedShadowRoot(element) : null),
        attributes: () => ({ ...locale(), 'data-incognito': browser.extension.inIncognitoContext }),
        follow: (surface: HTMLElement, signal: AbortSignal): void => {
            const zoomTo = (factor: number): void => {
                surface.style.setProperty('--page-zoom', `${factor}`);
            };
            const zoomed = (message: unknown): void => {
                if (Predicate.hasProperty(message, 'pageZoom') && Predicate.isNumber(message.pageZoom)) {
                    zoomTo(message.pageZoom);
                }
            };
            const stop = (): void => {
                browser.runtime.onMessage.removeListener(zoomed);
            };
            zoomTo(zoom);
            browser.runtime.onMessage.addListener(zoomed);
            signal.addEventListener('abort', stop);
            surface.addEventListener(
                'beforetoggle',
                ({ newState }) => {
                    if (newState === 'closed') {
                        stop();
                    }
                },
                { signal },
            );
        },
    }),
    favicon: (pageUrl: string, size: number): string => browser.runtime.getURL(`/_favicon/?${new URLSearchParams({ pageUrl, size: `${size}` }).toString()}`),
    forwardZoom: ({ tabId, newZoomFactor }: chrome.tabs.OnZoomChangeInfo): void => {
        Effect.promise(() => browser.tabs.sendMessage(tabId, { pageZoom: newZoomFactor })).pipe(Effect.ignoreCause, Effect.runFork);
    },
    holdsShortcut: ({ altKey, ctrlKey, metaKey }: KeyboardEvent | MouseEvent): boolean => altKey || ctrlKey || metaKey,
    localize: (): void => {
        Object.assign(document.documentElement, locale());
        [document, ...Array.from(document.querySelectorAll('template'), ({ content }) => content)]
            .flatMap((root) => [...root.querySelectorAll<HTMLElement>('[data-message]')])
            .forEach((element) => {
                const text = browser.i18n.getMessage(element.dataset['message'] ?? '');
                Object.assign(element, element instanceof HTMLInputElement ? { placeholder: text } : { textContent: text });
            });
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebExtension };
