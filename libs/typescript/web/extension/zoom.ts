import { Function, Predicate } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Zoom = {
    follow: (surface: HTMLElement, pageZoom: number, signal: AbortSignal): void => {
        const record = (zoom: number): void => {
            surface.style.setProperty('--page-zoom', `${zoom}`);
        };
        const zoomed = (message: unknown): void => {
            if (Predicate.hasProperty(message, 'pageZoom') && Predicate.isNumber(message.pageZoom)) {
                record(message.pageZoom);
            }
        };
        record(pageZoom);
        browser.runtime.onMessage.addListener(zoomed);
        signal.addEventListener('abort', () => browser.runtime.onMessage.removeListener(zoomed));
    },
    forward: ({ tabId, newZoomFactor }: chrome.tabs.OnZoomChangeInfo): void => {
        browser.tabs.sendMessage(tabId, { pageZoom: newZoomFactor }).catch(Function.constVoid);
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Zoom };
