import { Effect, Match, MutableRef, Option, type Scope } from 'effect';
import { localize } from '#/localize';
import { Zoom } from '#/zoom';

// --- [TYPES] ---------------------------------------------------------------------------

interface Options<K extends keyof HTMLElementTagNameMap> {
    readonly tag: `${string}-${string}`;
    readonly surface: K;
    readonly mode: ShadowRootMode;
    readonly css: string;
    readonly zoom: number;
}

// --- [SERVICES] ------------------------------------------------------------------------

const signals = new WeakMap<HTMLElement, AbortSignal>();

// --- [OPERATIONS] ----------------------------------------------------------------------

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

const open = <K extends keyof HTMLElementTagNameMap>({ tag, surface, mode, css, zoom }: Options<K>): { readonly surface: HTMLElementTagNameMap[K]; readonly signal: AbortSignal } => {
    const host = document.querySelector<HTMLElement>(tag) ?? document.createElement(tag);
    const root = browser.dom.openOrClosedShadowRoot(host) ?? host.attachShadow({ mode });
    const element = root.querySelector(surface) ?? document.createElement(surface);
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
                },
                { once: true },
            );
            [document, document.documentElement].forEach((parent) => observer.observe(parent, { childList: true }));
            signals.set(host, controller.signal);
            return controller.signal;
        }),
    );
    if (!element.isConnected) {
        const restore = MutableRef.make(focused());
        const refresh = (): void => {
            if (document.activeElement !== host) {
                MutableRef.set(restore, focused());
            }
        };
        root.adoptedStyleSheets = [':host > [popover] { zoom: calc(1 / var(--page-zoom)); color-scheme: light dark; &[data-incognito] { color-scheme: dark; } }', css].map((text) => {
            const sheet = new CSSStyleSheet();
            sheet.replaceSync(text);
            return sheet;
        });
        host.style.setProperty('all', 'initial', 'important');
        Object.assign(element, { popover: 'manual' } satisfies Partial<HTMLElement>);
        element.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
        localize(element);
        Zoom.follow(element, zoom, signal);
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
            (event) => {
                if (event instanceof ToggleEvent && event.newState === 'closed' && document.activeElement === host) {
                    MutableRef.get(restore)
                        .inner.pipe(
                            Option.filter((target) => target instanceof HTMLElement || target instanceof SVGElement || target instanceof MathMLElement),
                            Option.getOrUndefined,
                        )
                        ?.focus({ preventScroll: true });
                }
            },
            { signal },
        );
        ['toggle', 'transitionend', 'transitioncancel'].forEach((name) => {
            element.addEventListener(
                name,
                () => {
                    if (!element.matches(':popover-open') && (document.hidden || element.getAnimations().length === 0)) {
                        host.remove();
                    }
                },
                { signal },
            );
        });
        root.append(element);
        document.documentElement.append(host);
    }
    element.togglePopover(true);
    return { surface: element, signal };
};

const close = (surface: HTMLElement): void => {
    Match.value(surface.getRootNode()).pipe(
        Match.when(
            () => surface.matches(':popover-open'),
            () => surface.hidePopover(),
        ),
        Match.when(Match.instanceOf(ShadowRoot), ({ host }) => host.remove()),
        Match.option,
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const ContentUi = {
    open,
    close,
    mount: <K extends keyof HTMLElementTagNameMap>(options: Options<K>): Effect.Effect<ReturnType<typeof open<K>>, never, Scope.Scope> =>
        Effect.acquireRelease(
            Effect.sync(() => open(options)),
            ({ surface }) => Effect.sync(() => close(surface)),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ContentUi };
