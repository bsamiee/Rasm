import { Function, Match, MutableRef, Option, Predicate, UndefinedOr } from 'effect';
import { localize } from '#/localize';
import type { ExtensionPage } from '#/page';
import reset from '#/overlay.css?inline';

// --- [VALUES] --------------------------------------------------------------------------

const EMBEDDED = 'embed';
const REMOVED = 'disconnect';
const ZOOM_REQUEST = 'page-zoom';

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ZOOM]

const isPageZoom = Predicate.compose(Predicate.hasProperty('pageZoom'), Predicate.Struct({ pageZoom: Predicate.isNumber }));

const setZoom = (popover: HTMLElement, zoom: unknown): void => popover.style.setProperty('--page-zoom', Predicate.isNumber(zoom) ? String(zoom) : null);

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

const findHost = (tag: `${string}-${string}`): HTMLElement | null => document.querySelector<HTMLElement>(tag) ?? interactiveRoot().querySelector<HTMLElement>(tag);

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

    const updateZoom = (message: unknown): void => (isPageZoom(message) ? setZoom(popover, message.pageZoom) : undefined);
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

type EmbeddedPage = Pick<HTMLIFrameElement, 'src' | 'title'> & Partial<Pick<HTMLIFrameElement, 'allow'>>;

class ExtensionOverlay<K extends keyof HTMLElementTagNameMap> implements Disposable {
    readonly popover: HTMLElementTagNameMap[K];
    readonly signal: AbortSignal;
    readonly #root: ShadowRoot;
    readonly #pending = MutableRef.make<{ readonly zoom: boolean; readonly reveal: boolean; readonly onReveal: (() => void) | undefined }>({ zoom: false, reveal: false, onReveal: undefined });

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
        frame,
        deferred = frame !== undefined,
    }: {
        readonly tag: `${string}-${string}`;
        readonly popover: K;
        readonly mode?: ShadowRootMode;
        readonly css: string;
        readonly zoom?: number;
        readonly frame?: EmbeddedPage;
        readonly deferred?: boolean;
    }): Option.Option<ExtensionOverlay<K>> {
        return Option.flatMap(
            Option.liftPredicate(document, (page) => page.contentType === 'text/html' && (frame === undefined || page.hasFocus())),
            () => {
                const host = findHost(tag) ?? document.createElement(tag);
                const root = shadowOf(host) ?? host.attachShadow({ mode });
                const existing = root.querySelector(popoverTag);
                const overlay = new ExtensionOverlay(root, existing ?? document.createElement(popoverTag));
                const { popover, signal } = overlay;
                const show = existing === null ? connect(host, root, popover, signal) : () => popover.togglePopover(true);
                const isHidden = !popover.matches(':popover-open') || popover.inert;
                const needsZoom = zoom === undefined;
                const applyZoom = (factor: unknown): void => {
                    setZoom(popover, factor);
                    MutableRef.update(overlay.#pending, (state) => ({ ...state, zoom: false }));
                    overlay.#flush();
                };
                MutableRef.set(overlay.#pending, { zoom: isHidden && needsZoom, reveal: isHidden && deferred, onReveal: undefined });
                overlay.style(css);
                popover.inert = isHidden && (deferred || needsZoom);
                setZoom(popover, zoom);
                show();
                const isDrawn = popover.checkVisibility();
                (isDrawn ? undefined : host)?.remove();
                (isDrawn && needsZoom ? browser.runtime.sendMessage<typeof ZOOM_REQUEST, unknown>(ZOOM_REQUEST) : undefined)
                    ?.catch(Function.constUndefined)
                    .then((factor) => (signal.aborted ? undefined : applyZoom(factor)))
                    .catch(reportError);
                (isDrawn && frame !== undefined ? () => overlay.embed(frame) : undefined)?.();
                return isDrawn ? Option.some(overlay) : Option.none();
            },
        );
    }

    static close(tag: `${string}-${string}`): boolean {
        const popover = shadowOf(findHost(tag))?.querySelector<HTMLElement>(':popover-open');
        popover?.hidePopover();
        return Predicate.isNotNullish(popover);
    }

    static forwardPageZoom(): void {
        browser.tabs.onZoomChange.addListener(({ tabId, newZoomFactor }) => {
            browser.tabs.sendMessage(tabId, { pageZoom: newZoomFactor }).catch(Function.constVoid);
        });
        browser.runtime.onMessage.addListener((message: unknown, sender) => (message === ZOOM_REQUEST ? browser.tabs.getZoom(sender.tab?.id) : undefined));
    }

    style(css: string): void {
        const sheet = new CSSStyleSheet();
        sheet.replaceSync(reset + css);
        this.#root.adoptedStyleSheets = [sheet];
    }

    embed(page: EmbeddedPage): HTMLIFrameElement {
        const { signal } = this;
        const popover: HTMLElement = this.popover;
        popover.dispatchEvent(new Event(EMBEDDED));
        const embedController = new AbortController();
        const embedSignal = AbortSignal.any([signal, embedController.signal]);
        const name = crypto.getRandomValues(new Uint8Array(16)).toHex();
        const frame = Object.assign(document.createElement('iframe'), { ...page, name });
        const keystrokes = MutableRef.make('');
        const typingController = new AbortController();
        const keep = (event: KeyboardEvent): void => {
            const { key } = event;
            const isPlain = !(event.isComposing || event.ctrlKey || event.metaKey || event.altKey);
            const isCharacter = isPlain && [...key].length === 1;
            const isBackspace = isPlain && key === 'Backspace';
            const isIntercepted = isCharacter || isBackspace || key === 'Escape';
            (isIntercepted ? event : undefined)?.preventDefault();
            (isIntercepted ? event : undefined)?.stopImmediatePropagation();
            MutableRef.update(keystrokes, (before) => {
                const next = isCharacter ? `${before}${key}` : before;
                return isBackspace ? [...before].slice(0, -1).join('') : next;
            });
            (key === 'Escape' ? this : undefined)?.close();
        };
        const serve = (port: chrome.runtime.Port): void => {
            if (port.name === name) {
                browser.runtime.onConnect.removeListener(serve);
                const receive = Match.typeTags<typeof ExtensionPage.Message.Type, void>()({
                    Painted: () => {
                        const onReveal = (): void => {
                            typingController.abort();
                            frame.contentWindow?.focus();
                            port.postMessage({ typed: MutableRef.getAndSet(keystrokes, '') } satisfies typeof ExtensionPage.Reply.Type);
                        };
                        MutableRef.update(this.#pending, (state) => ({ ...state, onReveal }));
                        this.reveal();
                    },
                    Resized: ({ blockSize }) => popover.style.setProperty('--frame-block-size', `${blockSize}px`),
                });
                port.onMessage.addListener(receive);
                port.onDisconnect.addListener(() => (embedSignal.aborted ? undefined : this)?.close());
                embedSignal.addEventListener('abort', () => port.disconnect(), { once: true });
            }
        };
        popover.addEventListener(EMBEDDED, () => embedController.abort(), { once: true, signal: embedSignal });
        popover.addEventListener('beforetoggle', ({ newState }) => (newState === 'closed' ? typingController.abort() : undefined), { signal: typingController.signal });
        browser.runtime.onConnect.addListener(serve);
        embedSignal.addEventListener(
            'abort',
            () => {
                typingController.abort();
                browser.runtime.onConnect.removeListener(serve);
            },
            { once: true },
        );
        globalThis.addEventListener('keydown', keep, { capture: true, signal: typingController.signal });
        popover.addEventListener('pointerdown', ({ target }) => (target === popover ? this.close() : undefined), { capture: true, signal: embedSignal });
        popover.replaceChildren(frame);
        return frame;
    }

    reveal(): boolean {
        MutableRef.update(this.#pending, (state) => ({ ...state, reveal: false }));
        return this.#flush();
    }

    close(): void {
        (this.popover.isConnected ? this.popover : undefined)?.hidePopover();
    }

    [Symbol.dispose](): void {
        this.close();
    }

    #flush(): boolean {
        const isOpen = this.popover.matches(':popover-open');
        const { zoom, reveal, onReveal } = MutableRef.get(this.#pending);
        const isReady = isOpen && !(zoom || reveal);
        this.popover.inert &&= !isReady;
        MutableRef.update(this.#pending, (state) => (isReady ? { ...state, onReveal: undefined } : state));
        (isReady ? onReveal : undefined)?.();
        return isOpen;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionOverlay };
