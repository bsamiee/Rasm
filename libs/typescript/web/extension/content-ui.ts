import { Effect, MutableRef, Option, Predicate, type Scope } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Options<K extends keyof HTMLElementTagNameMap> {
    readonly tag: `${string}-${string}`;
    readonly surface: K;
    readonly mode: ShadowRootMode;
    readonly css: string | readonly string[];
    readonly zoom: number;
    readonly deferred?: boolean;
}

interface ContentUi<K extends keyof HTMLElementTagNameMap = keyof HTMLElementTagNameMap> {
    readonly surface: HTMLElementTagNameMap[K];
    readonly signal: AbortSignal;
    readonly setCss: (css: string | readonly string[]) => void;
    readonly reveal: () => void;
}

// --- [SERVICES] ------------------------------------------------------------------------

const signals = new WeakMap<HTMLElement, AbortSignal>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const scopes = (root: ParentNode): readonly ParentNode[] => [root, ...[...root.querySelectorAll('template')].flatMap(({ content }) => scopes(content))];

const localize = (root: HTMLElement): void => {
    Object.assign(root, { lang: browser.i18n.getUILanguage(), dir: browser.i18n.getMessage('@@bidi_dir') });
    scopes(root)
        .flatMap((scope) => [...scope.querySelectorAll<HTMLElement>('[data-message]')])
        .forEach((element) => {
            const text = browser.i18n.getMessage(element.dataset['message'] ?? '');
            Object.assign(element, element instanceof HTMLInputElement ? { placeholder: text } : { textContent: text });
        });
};

const replaceSheet = (sheet: CSSStyleSheet | undefined, text: string): CSSStyleSheet => {
    const next = sheet ?? new CSSStyleSheet();
    next.replaceSync(text);
    return next;
};

const applySheets = (root: ShadowRoot, css: string | readonly string[]): void => {
    const [existing] = root.adoptedStyleSheets;
    const base = existing ?? replaceSheet(undefined, '@layer reset, tokens, base, components, motion; @layer reset { :host > [popover] { zoom: calc(1 / var(--page-zoom)); color-scheme: light dark; &[data-incognito] { color-scheme: dark; } } }');
    Object.assign(root, { adoptedStyleSheets: [base, ...(Predicate.isString(css) ? [css] : css).map((text, index) => replaceSheet(root.adoptedStyleSheets[index + 1], text))] } satisfies Partial<ShadowRoot>);
};

const deepActive = (root: DocumentOrShadowRoot): Option.Option<Element> =>
    Option.fromNullishOr(root.activeElement).pipe(
        Option.map((active) =>
            Option.fromNullishOr(active instanceof HTMLElement ? browser.dom.openOrClosedShadowRoot(active) : null).pipe(
                Option.flatMap(deepActive),
                Option.getOrElse(() => active),
            ),
        ),
    );

const focused = () => ({ frame: document.activeElement instanceof HTMLIFrameElement, inner: deepActive(document) });

const connectSurface = <K extends keyof HTMLElementTagNameMap>(
    element: HTMLElementTagNameMap[K],
    { container, host, root, css, zoom, signal }: { readonly container: HTMLElement; readonly host: HTMLElement; readonly root: ShadowRoot; readonly css: Options<K>['css']; readonly zoom: number; readonly signal: AbortSignal },
): void => {
    const restore = MutableRef.make(focused());
    const refresh = (): void => {
        if (document.activeElement !== host) {
            MutableRef.set(restore, focused());
        }
    };
    const recordZoom = (value: number) => element.style.setProperty('--page-zoom', `${value}`);
    const zoomed = (message: unknown): void => {
        if (Predicate.hasProperty(message, 'pageZoom') && Predicate.isNumber(message.pageZoom)) {
            recordZoom(message.pageZoom);
        }
    };
    applySheets(root, css);
    host.style.setProperty('all', 'initial', 'important');
    Object.assign(element, { popover: 'manual' } satisfies Partial<HTMLElement>);
    element.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
    localize(element);
    recordZoom(zoom);
    browser.runtime.onMessage.addListener(zoomed);
    signal.addEventListener('abort', () => browser.runtime.onMessage.removeListener(zoomed), { once: true });
    document.addEventListener('focusin', refresh, { capture: true, signal });
    globalThis.addEventListener('blur', refresh, { signal });
    host.addEventListener(
        'focus',
        ({ relatedTarget }) => {
            MutableRef.update(restore, ({ frame, inner }) => ({ frame, inner: Option.filter(inner, () => relatedTarget !== null || frame) }));
        },
        { signal },
    );
    element.addEventListener(
        'beforetoggle',
        (event) =>
            event instanceof ToggleEvent && event.newState === 'closed' && document.activeElement === host
                ? MutableRef.get(restore)
                      .inner.pipe(
                          Option.filter((target) => target instanceof HTMLElement || target instanceof SVGElement || target instanceof MathMLElement),
                          Option.getOrUndefined,
                      )
                      ?.focus({ preventScroll: true })
                : undefined,
        { signal },
    );
    ['toggle', 'transitionend', 'transitioncancel', 'animationend', 'animationcancel'].forEach((name) => element.addEventListener(name, () => (!element.matches(':popover-open') && (document.hidden || element.getAnimations().length === 0) ? host.remove() : undefined), { signal }));
    root.append(element);
    container.append(host);
};

const open = <K extends keyof HTMLElementTagNameMap>(options: Options<K>): Option.Option<ContentUi<K>> =>
    Option.fromNullishOr(document instanceof HTMLDocument ? document.documentElement : null).pipe(
        Option.flatMap((container) => {
            const host = document.querySelector<HTMLElement>(options.tag) ?? document.createElement(options.tag);
            const root = browser.dom.openOrClosedShadowRoot(host) ?? host.attachShadow({ mode: options.mode });
            const element = root.querySelector(options.surface) ?? document.createElement(options.surface);
            if (!('popover' in element)) {
                return Option.none();
            }
            const signal = Option.fromUndefinedOr(signals.get(host)).pipe(
                Option.filter(({ aborted }) => !aborted),
                Option.getOrElse(() => {
                    const controller = new AbortController();
                    const observer = new MutationObserver(() => (host.isConnected ? undefined : controller.abort()));
                    controller.signal.addEventListener(
                        'abort',
                        () => {
                            observer.disconnect();
                            signals.delete(host);
                        },
                        { once: true },
                    );
                    [document, container].forEach((parent) => observer.observe(parent, { childList: true }));
                    signals.set(host, controller.signal);
                    return controller.signal;
                }),
            );
            const reveal = (): void => {
                if (!element.isConnected) {
                    return;
                }
                Object.assign(element, { inert: false } satisfies Partial<HTMLElement>);
                element.togglePopover(true);
            };
            if (!element.isConnected) {
                connectSurface(element, { container, host, root, css: options.css, zoom: options.zoom, signal });
            }
            Object.assign(element, { inert: options.deferred === true } satisfies Partial<HTMLElement>);
            if (options.deferred !== true) {
                reveal();
            }
            return Option.some({ surface: element, signal, setCss: (next) => applySheets(root, next), reveal });
        }),
    );

const close = (surface: HTMLElement): void => {
    if (surface.matches(':popover-open')) {
        surface.hidePopover();
        return;
    }
    const root = surface.getRootNode();
    if (root instanceof ShadowRoot) {
        root.host.remove();
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const ContentUi = {
    open,
    close,
    localize,
    mount: <K extends keyof HTMLElementTagNameMap>(options: Options<K>): Effect.Effect<Option.Option<ContentUi<K>>, never, Scope.Scope> =>
        Effect.acquireRelease(
            Effect.sync(() => open(options)),
            (found) =>
                found.pipe(
                    Option.map(({ surface }) => Effect.sync(() => close(surface))),
                    Effect.transposeOption,
                ),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ContentUi };
