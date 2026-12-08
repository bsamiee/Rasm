import { Function, Predicate } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Zoom = {
    follow: (surface: HTMLElement, pageZoom: number, signal: AbortSignal): void => {
        const counter = (zoom: number): void => {
            surface.style.setProperty('zoom', `${1 / zoom}`);
        };
        const zoomed = (message: unknown): void => {
            if (Predicate.hasProperty(message, 'pageZoom') && Predicate.isNumber(message.pageZoom)) {
                counter(message.pageZoom);
            }
        };
        counter(pageZoom);
        browser.runtime.onMessage.addListener(zoomed);
        signal.addEventListener('abort', () => browser.runtime.onMessage.removeListener(zoomed));
    },
    forward: ({ tabId, newZoomFactor }: chrome.tabs.OnZoomChangeInfo): void => {
        browser.tabs.sendMessage(tabId, { pageZoom: newZoomFactor }).catch(Function.constVoid);
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Zoom };
