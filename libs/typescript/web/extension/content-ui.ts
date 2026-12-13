import { Array, Effect, Option, Predicate, type Scope } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Options<K extends keyof HTMLElementTagNameMap> {
    readonly tag: `${string}-${string}`;
    readonly surface: K;
    readonly mode: ShadowRootMode;
    readonly css: string | readonly string[];
    readonly zoom: number;
    readonly deferred?: boolean;
}

interface ContentUiHandle<K extends keyof HTMLElementTagNameMap = keyof HTMLElementTagNameMap> {
    readonly surface: HTMLElementTagNameMap[K];
    readonly signal: AbortSignal;
    readonly setCss: (css: string | readonly string[]) => void;
    readonly reveal: () => boolean;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const TEARDOWN_EVENTS = ['toggle', 'transitionend', 'transitioncancel', 'animationend', 'animationcancel'] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const signals = new WeakMap<HTMLElement, AbortSignal>();
const focusState = new WeakMap<HTMLElement, { readonly frame: boolean; readonly inner: Option.Option<Element> }>();
const sheetText = new WeakMap<CSSStyleSheet, string>();

const isZoomMessage = Predicate.compose(Predicate.hasProperty('pageZoom'), Predicate.Struct({ pageZoom: Predicate.isNumber }));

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

const replaceSheet = (sheet: CSSStyleSheet | undefined, text: string): CSSStyleSheet =>
    Option.fromUndefinedOr(sheet).pipe(
        Option.filter((held) => sheetText.get(held) === text),
        Option.getOrElse(() => {
            const next = sheet ?? new CSSStyleSheet();
            next.replaceSync(text);
            sheetText.set(next, text);
            return next;
        }),
    );

const applySheets = (root: ShadowRoot, css: string | readonly string[]): void => {
    const current = root.adoptedStyleSheets;
    const [existing] = current;
    const base = existing ?? replaceSheet(undefined, '@layer reset, tokens, base, components, motion; @layer reset { :host > [popover] { zoom: calc(1 / var(--page-zoom)); color-scheme: light dark; &[data-incognito] { color-scheme: dark; } } }');
    const next = [base, ...Array.ensure(css).map((text, index) => replaceSheet(current[index + 1], text))];
    Object.assign(root, next.length !== current.length || next.some((sheet, index) => sheet !== current[index]) ? ({ adoptedStyleSheets: next } satisfies Partial<ShadowRoot>) : {});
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

const open = <K extends keyof HTMLElementTagNameMap>(options: Options<K>): Option.Option<ContentUiHandle<K>> =>
    Option.gen(function* () {
        const container = yield* Option.fromNullishOr(document instanceof HTMLDocument ? document.documentElement : null);
        const host = document.querySelector<HTMLElement>(options.tag) ?? document.createElement(options.tag);
        const root = browser.dom.openOrClosedShadowRoot(host) ?? host.attachShadow({ mode: options.mode });
        const signal = Option.fromUndefinedOr(signals.get(host)).pipe(
            Option.filter(({ aborted }) => !aborted),
            Option.getOrElse(() => {
                const controller = new AbortController();
                const observer = new MutationObserver(() => {
                    if (!host.isConnected) {
                        controller.abort();
                    }
                });
                controller.signal.addEventListener(
                    'abort',
                    () => {
                        observer.disconnect();
                        signals.delete(host);
                        focusState.delete(host);
                    },
                    { once: true },
                );
                [document, container].forEach((parent) => observer.observe(parent, { childList: true }));
                signals.set(host, controller.signal);
                return controller.signal;
            }),
        );
        const surface =
            root.querySelector(options.surface) ??
            (yield* Option.liftPredicate(document.createElement(options.surface), (node) => 'popover' in node).pipe(
                Option.map((element) => {
                    focusState.set(host, focused());
                    const refresh = (): void => {
                        if (document.activeElement !== host) {
                            focusState.set(host, focused());
                        }
                    };
                    const zoomed = (message: unknown): void => {
                        if (isZoomMessage(message)) {
                            element.style.setProperty('--page-zoom', `${message.pageZoom}`);
                        }
                    };
                    host.style.setProperty('all', 'initial', 'important');
                    Object.assign(element, { popover: 'manual' } satisfies Partial<HTMLElement>);
                    element.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
                    localize(element);
                    browser.runtime.onMessage.addListener(zoomed);
                    signal.addEventListener('abort', () => browser.runtime.onMessage.removeListener(zoomed), { once: true });
                    document.addEventListener('focusin', refresh, { capture: true, signal });
                    globalThis.addEventListener('blur', refresh, { signal });
                    host.addEventListener(
                        'focus',
                        ({ relatedTarget }) => {
                            const prior = focusState.get(host);
                            if (prior !== undefined && relatedTarget === null && !prior.frame) {
                                focusState.set(host, { frame: prior.frame, inner: Option.none() });
                            }
                        },
                        { signal },
                    );
                    element.addEventListener(
                        'beforetoggle',
                        (event) => {
                            if (event instanceof ToggleEvent && event.newState === 'closed' && document.activeElement === host) {
                                const target = Option.fromUndefinedOr(focusState.get(host)).pipe(
                                    Option.flatMap(({ inner }) => inner),
                                    Option.filter((node): node is HTMLElement | SVGElement | MathMLElement => node instanceof HTMLElement || node instanceof SVGElement || node instanceof MathMLElement),
                                );
                                if (Option.isSome(target)) {
                                    target.value.focus({ preventScroll: true });
                                }
                            }
                        },
                        { signal },
                    );
                    TEARDOWN_EVENTS.forEach((name) =>
                        element.addEventListener(
                            name,
                            () => {
                                if (!element.matches(':popover-open') && (document.hidden || element.getAnimations().length === 0)) {
                                    host.remove();
                                }
                            },
                            { signal },
                        ),
                    );
                    root.append(element);
                    container.append(host);
                    return element;
                }),
            ));
        applySheets(root, options.css);
        surface.style.setProperty('--page-zoom', `${options.zoom}`);
        Object.assign(surface, { inert: options.deferred === true && (surface.inert || !surface.matches(':popover-open')) } satisfies Partial<HTMLElement>).togglePopover(options.deferred !== true || surface.matches(':popover-open'));
        return { surface, signal, setCss: (next) => applySheets(root, next), reveal: () => surface.isConnected && Object.assign(surface, { inert: false } satisfies Partial<HTMLElement>).togglePopover(true) };
    });

const close = (surface: HTMLElement): void =>
    surface.matches(':popover-open')
        ? surface.hidePopover()
        : Option.liftPredicate(surface.getRootNode(), (root) => root instanceof ShadowRoot)
              .pipe(Option.match({ onNone: () => surface, onSome: ({ host }) => host }))
              .remove();

// --- [COMPOSITION] ---------------------------------------------------------------------

const ContentUi = {
    open,
    close,
    localize,
    mount: <K extends keyof HTMLElementTagNameMap>(options: Options<K>): Effect.Effect<Option.Option<ContentUiHandle<K>>, never, Scope.Scope> =>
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
