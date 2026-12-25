import { MutableRef, Option, Predicate, UndefinedOr } from 'effect';
import { localize } from '#/localize';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPageZoom = Predicate.compose(Predicate.hasProperty('pageZoom'), Predicate.Struct({ pageZoom: Predicate.isNumber }));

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
    const screen = innermost(document, 'fullscreenElement');
    return modalDialog(document) ?? [...document.querySelectorAll<HTMLDialogElement>('dialog:modal')].at(-1) ?? shadowOf(screen) ?? screen ?? document.documentElement;
};

// --- [TYPES] ---------------------------------------------------------------------------

class ExtensionOverlay<K extends keyof HTMLElementTagNameMap> implements Disposable {
    readonly popover: HTMLElementTagNameMap[K];
    readonly signal: AbortSignal;
    readonly #host: HTMLElement;
    readonly #root: ShadowRoot;
    readonly #observer: MutationObserver;

    private constructor(host: HTMLElement, root: ShadowRoot, popover: HTMLElementTagNameMap[K]) {
        const removed = new AbortController();
        const { signal } = removed;
        this.popover = popover;
        this.signal = signal;
        this.#host = host;
        this.#root = root;
        const follow = (): void => (host.parentNode === null || host.parentNode === document.documentElement || host.matches('[data-closing]') ? removed.abort() : this.#place());
        this.#observer = new MutationObserver(() => (host.isConnected ? undefined : follow()));
        ['toggle', 'focusin', 'fullscreenchange'].forEach((name) => document.addEventListener(name, ({ type }) => (host.matches('[data-closing]') ? undefined : this.#place(type === 'fullscreenchange' && document.fullscreenElement !== null)), { capture: true, signal }));
        signal.addEventListener('abort', () => this.#observer.disconnect(), { once: true });
    }

    static open<K extends keyof HTMLElementTagNameMap>({
        tag,
        popover: name,
        mode = 'closed',
        css,
        zoom,
        deferred = false,
    }: {
        readonly tag: `${string}-${string}`;
        readonly popover: K;
        readonly mode?: ShadowRootMode;
        readonly css: string;
        readonly zoom: number;
        readonly deferred?: boolean;
    }): Option.Option<ExtensionOverlay<K>> {
        return Option.flatMap(
            Option.liftPredicate(document, (held) => held instanceof HTMLDocument),
            () => {
                const host = document.querySelector<HTMLElement>(tag) ?? interactiveRoot().querySelector<HTMLElement>(tag) ?? document.createElement(tag);
                const root = browser.dom.openOrClosedShadowRoot(host) ?? host.attachShadow({ mode });
                const held = root.querySelector(name);
                const overlay = held === null ? new ExtensionOverlay(host, root, document.createElement(name)).#connect() : new ExtensionOverlay(host, root, held);
                const { popover } = overlay;
                overlay.style(css);
                popover.style.setProperty('--page-zoom', `${zoom}`);
                popover.inert = deferred && (popover.inert || !popover.matches(':popover-open'));
                overlay.#place();
                const isDrawn = popover.checkVisibility();
                (isDrawn ? undefined : host)?.remove();
                return isDrawn ? Option.some(overlay) : Option.none();
            },
        );
    }

    style(css: string): void {
        const sheet = new CSSStyleSheet();
        sheet.replaceSync(`@layer reset, tokens, base, components, motion; @layer reset { :host > [popover] { zoom: calc(1 / var(--page-zoom)); color-scheme: light dark; &[data-incognito] { color-scheme: dark; } &[inert] { opacity: 0; } } }${css}`);
        this.#root.adoptedStyleSheets = [sheet];
    }

    reveal(): boolean {
        this.popover.inert = false;
        return this.popover.isConnected && this.popover.togglePopover(true);
    }

    close(): void {
        this.popover.hidePopover();
    }

    [Symbol.dispose](): void {
        this.close();
    }

    #connect(): this {
        const host = this.#host;
        const popover: HTMLElement = this.popover;
        const { signal } = this;
        const zoomed = (message: unknown): void => (isPageZoom(message) ? popover.style.setProperty('--page-zoom', `${message.pageZoom}`) : undefined);
        this.#returnFocus();
        popover.addEventListener(
            'toggle',
            ({ newState }) => {
                Promise.allSettled(document.hidden || newState === 'open' ? [] : popover.getAnimations().map(({ finished }) => finished))
                    .then(() => (popover.matches(':popover-open') ? undefined : host.remove()))
                    .catch(reportError);
            },
            { signal },
        );
        browser.runtime.onMessage.addListener(zoomed);
        signal.addEventListener('abort', () => browser.runtime.onMessage.removeListener(zoomed), { once: true });
        host.style.setProperty('all', 'initial', 'important');
        popover.popover = 'manual';
        popover.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
        localize(popover);
        this.#root.append(popover);
        return this;
    }

    #place(isCovered = false): void {
        const { documentElement } = document;
        const host = this.#host;
        const popover: HTMLElement = this.popover;
        const { isConnected, parentNode } = host;
        const parent = interactiveRoot();
        const isMoving = !isConnected || parentNode !== parent;
        (isMoving && isConnected ? parent : undefined)?.moveBefore(host, null);
        (isConnected ? undefined : parent)?.append(host);
        (isCovered || (isMoving && parent !== documentElement) ? popover : undefined)?.hidePopover();
        popover.togglePopover(true);
        [document, documentElement, host.getRootNode()].forEach((node) => this.#observer.observe(node, { childList: true, subtree: parent !== documentElement }));
        (parent instanceof HTMLDialogElement ? parent : undefined)?.addEventListener('beforetoggle', this.#leave, { signal: this.signal });
    }

    readonly #leave = ({ target, newState }: ToggleEvent): void => {
        (newState === 'closed' && target === this.#host.parentElement ? document.documentElement : undefined)?.moveBefore(this.#host, null);
    };

    #returnFocus(): void {
        const host = this.#host;
        const popover: HTMLElement = this.popover;
        const { signal } = this;
        const focused = () => ({ frame: document.activeElement instanceof HTMLIFrameElement, element: innermost(document, 'activeElement') });
        const prior = MutableRef.make(focused());
        const track = () => {
            MutableRef.update(prior, (held) => (document.activeElement === host ? held : focused()));
        };
        document.addEventListener('focusin', track, { capture: true, signal });
        globalThis.addEventListener('blur', track, { signal });
        host.addEventListener(
            'focus',
            ({ relatedTarget }) => {
                MutableRef.update(prior, (held) => (relatedTarget === null && !held.frame ? { ...held, element: null } : held));
            },
            { signal },
        );
        popover.addEventListener(
            'beforetoggle',
            ({ newState }) => {
                host.toggleAttribute('data-closing', newState === 'closed');
                const { element } = MutableRef.get(prior);
                const returning = newState === 'closed' && document.activeElement === host;
                (returning && innermost(document, 'activeElement') instanceof HTMLIFrameElement ? globalThis : undefined)?.focus();
                (returning && (element instanceof HTMLElement || element instanceof SVGElement || element instanceof MathMLElement) ? element : undefined)?.focus({ preventScroll: true });
            },
            { signal },
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionOverlay };
