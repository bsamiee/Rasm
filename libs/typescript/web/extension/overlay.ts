import { Function, MutableRef, Option, Predicate, UndefinedOr } from 'effect';
import { localize } from '#/localize';

// --- [VALUES] --------------------------------------------------------------------------

const REMOVED = 'disconnect';
const ZOOM_PORT = 'page-zoom';

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ZOOM]

const isPageZoom = Predicate.compose(Predicate.hasProperty('pageZoom'), Predicate.Struct({ pageZoom: Predicate.isNumber }));

const requestZoom = (apply: (zoom: number) => void): void => {
    const { promise, resolve } = Promise.withResolvers<number>();
    const port = browser.runtime.connect({ name: ZOOM_PORT });
    port.onMessage.addListener(resolve);
    port.onDisconnect.addListener(() => resolve(1));
    promise.then(apply).catch(reportError);
};

// --- [PAGE]

const shadowOf = (element: Element | null): ShadowRoot | undefined => (element instanceof HTMLElement ? (browser.dom.openOrClosedShadowRoot(element) ?? undefined) : undefined);

const innermost = (root: DocumentOrShadowRoot, key: 'activeElement' | 'fullscreenElement'): Element | null => {
    const { [key]: element } = root;
    const shadow = shadowOf(element);
    return shadow === undefined ? element : (innermost(shadow, key) ?? element);
};

const modalDialog = (root: Document | ShadowRoot): HTMLDialogElement | undefined =>
    root
        .elementsFromPoint(0, 0)
        .values()
        .filter((element) => element.getRootNode() === root)
        .map((element) => (element instanceof HTMLDialogElement && element.matches(':modal') ? element : UndefinedOr.map(shadowOf(element), modalDialog)))
        .find(Predicate.isNotUndefined);

const interactiveRoot = (): Element | ShadowRoot => {
    const fullscreenElement = innermost(document, 'fullscreenElement');
    return modalDialog(document) ?? [...document.querySelectorAll<HTMLDialogElement>('dialog:modal')].at(-1) ?? shadowOf(fullscreenElement) ?? fullscreenElement ?? document.documentElement;
};

// --- [POPOVER]

const connect = (host: HTMLElement, root: ShadowRoot, popover: HTMLElement, signal: AbortSignal): (() => void) => {
    const { documentElement } = document;
    const isClosing = MutableRef.make(false);
    const lastFocus = MutableRef.make(innermost(document, 'activeElement'));

    const leave = ({ target, newState }: ToggleEvent): void => (newState === 'closed' && target === host.parentElement ? documentElement.moveBefore(host, null) : undefined);
    const place = (isCovered = false): void => {
        const parent = interactiveRoot();
        const isElsewhere = host.parentNode !== parent;
        if (isElsewhere) {
            parent[host.isConnected ? 'moveBefore' : 'insertBefore'](host, null);
            (parent instanceof HTMLDialogElement ? parent : undefined)?.addEventListener('beforetoggle', leave, { signal });
            [document, documentElement, host.getRootNode()].forEach((node) => observer.observe(node, { childList: true, subtree: parent !== documentElement }));
        }
        (isCovered || (isElsewhere && parent !== documentElement) ? popover : undefined)?.hidePopover();
        popover.togglePopover(true);
    };
    const reattach = ({ type }: Event): void => (MutableRef.get(isClosing) ? undefined : place(type === 'fullscreenchange' && document.fullscreenElement !== null));
    const observer = new MutationObserver(() => {
        if (!host.isConnected) {
            const isDropped = host.parentNode === null || host.parentNode === documentElement || MutableRef.get(isClosing);
            (isDropped ? () => popover.dispatchEvent(new Event(REMOVED)) : place)();
        }
    });
    const settle = ({ newState }: ToggleEvent): void => {
        Promise.allSettled(document.hidden || newState === 'open' ? [] : popover.getAnimations().map(({ finished }) => finished))
            .then(() => (popover.matches(':popover-open') ? place() : host.remove()))
            .catch(reportError);
    };

    const recordFocus = (): void => {
        MutableRef.update(lastFocus, (last) => (document.activeElement === host ? last : innermost(document, 'activeElement')));
    };
    const enter = ({ relatedTarget }: FocusEvent): void => {
        MutableRef.update(lastFocus, (last) => (relatedTarget === null && !(last instanceof HTMLIFrameElement) ? null : last));
    };
    const returnFocus = ({ newState }: ToggleEvent): void => {
        MutableRef.set(isClosing, newState === 'closed');
        if (newState === 'closed' && document.activeElement === host) {
            const last = MutableRef.get(lastFocus);
            (innermost(document, 'activeElement') instanceof HTMLIFrameElement ? globalThis : undefined)?.focus();
            (last instanceof HTMLElement || last instanceof SVGElement || last instanceof MathMLElement ? last : undefined)?.focus({ preventScroll: true });
        }
    };

    const updateZoom = (message: unknown): void => (isPageZoom(message) ? popover.style.setProperty('--page-zoom', `${message.pageZoom}`) : undefined);
    const release = (): void => {
        observer.disconnect();
        browser.runtime.onMessage.removeListener(updateZoom);
    };

    ['toggle', 'focusin', 'fullscreenchange'].forEach((name) => document.addEventListener(name, reattach, { capture: true, signal }));
    document.addEventListener('focusin', recordFocus, { capture: true, signal });
    globalThis.addEventListener('blur', recordFocus, { signal });
    host.addEventListener('focus', enter, { signal });
    popover.addEventListener('beforetoggle', returnFocus, { signal });
    popover.addEventListener('toggle', settle, { signal });
    browser.runtime.onMessage.addListener(updateZoom);
    signal.addEventListener('abort', release, { once: true });

    host.style.setProperty('all', 'initial', 'important');
    popover.setAttribute('popover', 'manual');
    popover.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
    localize(popover);
    root.append(popover);
    return place;
};

// --- [TYPES] ---------------------------------------------------------------------------

class ExtensionOverlay<K extends keyof HTMLElementTagNameMap> implements Disposable {
    readonly popover: HTMLElementTagNameMap[K];
    readonly signal: AbortSignal;
    readonly #root: ShadowRoot;

    private constructor(root: ShadowRoot, popover: HTMLElementTagNameMap[K]) {
        const removalController = new AbortController();
        popover.addEventListener(REMOVED, () => removalController.abort(), { once: true });
        this.popover = popover;
        this.signal = removalController.signal;
        this.#root = root;
    }

    static open<K extends keyof HTMLElementTagNameMap>({
        tag,
        popover: popoverTag,
        mode = 'closed',
        css,
        zoom,
        deferred = false,
    }: {
        readonly tag: `${string}-${string}`;
        readonly popover: K;
        readonly mode?: ShadowRootMode;
        readonly css: string;
        readonly zoom?: number;
        readonly deferred?: boolean;
    }): Option.Option<ExtensionOverlay<K>> {
        return Option.flatMap(
            Option.liftPredicate(document, (page) => page instanceof HTMLDocument),
            () => {
                const host = document.querySelector<HTMLElement>(tag) ?? interactiveRoot().querySelector<HTMLElement>(tag) ?? document.createElement(tag);
                const root = shadowOf(host) ?? host.attachShadow({ mode });
                const existing = root.querySelector(popoverTag);
                const overlay = new ExtensionOverlay(root, existing ?? document.createElement(popoverTag));
                const { popover, signal } = overlay;
                const show = existing === null ? connect(host, root, popover, signal) : () => popover.togglePopover(true);
                const applyZoom = (factor: number): void => {
                    popover.style.setProperty('--page-zoom', `${factor}`);
                    popover.inert &&= deferred;
                };
                overlay.style(css);
                popover.inert ||= !popover.matches(':popover-open');
                (zoom === undefined ? requestZoom : (apply: typeof applyZoom) => apply(zoom))(applyZoom);
                show();
                const isDrawn = popover.checkVisibility();
                (isDrawn ? undefined : host)?.remove();
                return isDrawn ? Option.some(overlay) : Option.none();
            },
        );
    }

    static forwardPageZoom(): void {
        browser.tabs.onZoomChange.addListener(({ tabId, newZoomFactor }) => {
            browser.tabs.sendMessage(tabId, { pageZoom: newZoomFactor }).catch(Function.constVoid);
        });
        browser.runtime.onConnect.addListener((port) => {
            (port.name === ZOOM_PORT ? browser.tabs.getZoom(port.sender?.tab?.id) : undefined)
                ?.then((zoom) => port.postMessage(zoom))
                .then(() => port.disconnect())
                .catch(reportError);
        });
    }

    style(css: string): void {
        const sheet = new CSSStyleSheet();
        sheet.replaceSync(`@layer reset { :host > [popover] { zoom: calc(1 / var(--page-zoom)); color-scheme: light dark; &[data-incognito] { color-scheme: dark; } &[inert] { opacity: 0; } } }${css}`);
        this.#root.adoptedStyleSheets = [sheet];
    }

    reveal(): boolean {
        const isOpen = this.popover.matches(':popover-open');
        this.popover.inert &&= !isOpen;
        return isOpen;
    }

    close(): void {
        this.popover.hidePopover();
    }

    [Symbol.dispose](): void {
        this.close();
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionOverlay };
