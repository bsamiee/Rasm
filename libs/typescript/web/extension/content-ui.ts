import { MutableRef, Option, Predicate } from 'effect';
import { localize } from '#/localize';

// --- [VALUES] --------------------------------------------------------------------------

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPageZoom = Predicate.compose(Predicate.hasProperty('pageZoom'), Predicate.Struct({ pageZoom: Predicate.isNumber }));

const activeElement = ({ activeElement: active }: DocumentOrShadowRoot): Element | null => {
    const shadow = active instanceof HTMLElement ? browser.dom.openOrClosedShadowRoot(active) : null;
    return shadow === null ? active : (activeElement(shadow) ?? active);
};

// --- [TYPES] ---------------------------------------------------------------------------

class ContentUi<K extends keyof HTMLElementTagNameMap> implements Disposable {
    readonly surface: HTMLElementTagNameMap[K];
    readonly signal: AbortSignal;
    readonly #host: HTMLElement;
    readonly #root: ShadowRoot;

    private constructor(host: HTMLElement, root: ShadowRoot, surface: HTMLElementTagNameMap[K]) {
        const removed = new AbortController();
        const observer = new MutationObserver(() => (host.isConnected ? undefined : removed.abort()));
        [document, document.documentElement].forEach((parent) => observer.observe(parent, { childList: true }));
        removed.signal.addEventListener('abort', () => observer.disconnect(), { once: true });
        this.surface = surface;
        this.signal = removed.signal;
        this.#host = host;
        this.#root = root;
    }

    static open<K extends keyof HTMLElementTagNameMap>({
        tag,
        surface: name,
        mode = 'closed',
        css,
        zoom,
        deferred = false,
    }: {
        readonly tag: `${string}-${string}`;
        readonly surface: K;
        readonly mode?: ShadowRootMode;
        readonly css: string;
        readonly zoom: number;
        readonly deferred?: boolean;
    }): Option.Option<ContentUi<K>> {
        return Option.map(
            Option.liftPredicate(document, (held) => held instanceof HTMLDocument),
            ({ documentElement }) => {
                const host = documentElement.querySelector<HTMLElement>(`:scope > ${tag}`) ?? document.createElement(tag);
                const root = browser.dom.openOrClosedShadowRoot(host) ?? host.attachShadow({ mode });
                const held = root.querySelector(name);
                const ui = held === null ? new ContentUi(host, root, document.createElement(name)).#connect() : new ContentUi(host, root, held);
                const { surface } = ui;
                ui.style(css);
                surface.style.setProperty('--page-zoom', `${zoom}`);
                surface.inert = deferred && (surface.inert || !surface.matches(':popover-open'));
                surface.togglePopover(true);
                return ui;
            },
        );
    }

    style(css: string): void {
        const sheet = new CSSStyleSheet();
        sheet.replaceSync(`@layer reset, tokens, base, components, motion; @layer reset { :host > [popover] { zoom: calc(1 / var(--page-zoom)); color-scheme: light dark; &[data-incognito] { color-scheme: dark; } &[inert] { opacity: 0; } } }${css}`);
        this.#root.adoptedStyleSheets = [sheet];
    }

    reveal(): boolean {
        this.surface.inert = false;
        return this.surface.isConnected && this.surface.togglePopover(true);
    }

    close(): void {
        this.surface.hidePopover();
    }

    [Symbol.dispose](): void {
        this.close();
    }

    #connect(): this {
        const host = this.#host;
        const surface: HTMLElement = this.surface;
        const { signal } = this;
        const zoomed = (message: unknown): void => (isPageZoom(message) ? surface.style.setProperty('--page-zoom', `${message.pageZoom}`) : undefined);
        this.#returnFocus();
        surface.addEventListener(
            'toggle',
            ({ newState }) => {
                Promise.allSettled(document.hidden || newState === 'open' ? [] : surface.getAnimations().map(({ finished }) => finished))
                    .then(() => (surface.matches(':popover-open') ? undefined : host.remove()))
                    .catch(reportError);
            },
            { signal },
        );
        browser.runtime.onMessage.addListener(zoomed);
        signal.addEventListener('abort', () => browser.runtime.onMessage.removeListener(zoomed), { once: true });
        host.style.setProperty('all', 'initial', 'important');
        surface.popover = 'manual';
        surface.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
        localize(surface);
        this.#root.append(surface);
        document.documentElement.append(host);
        return this;
    }

    #returnFocus(): void {
        const host = this.#host;
        const surface: HTMLElement = this.surface;
        const { signal } = this;
        const focused = () => ({ frame: document.activeElement instanceof HTMLIFrameElement, element: activeElement(document) });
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
        surface.addEventListener(
            'beforetoggle',
            ({ newState }) => {
                const { element } = MutableRef.get(prior);
                const returning = newState === 'closed' && document.activeElement === host;
                (returning && activeElement(document) instanceof HTMLIFrameElement ? globalThis : undefined)?.focus();
                (returning && (element instanceof HTMLElement || element instanceof SVGElement || element instanceof MathMLElement) ? element : undefined)?.focus({ preventScroll: true });
            },
            { signal },
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ContentUi };
