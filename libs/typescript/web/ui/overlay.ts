import { Effect, Function, Option, Predicate, Record, type Scope } from 'effect';
import reset from '#/overlay.css?inline';

// --- [TYPES] ---------------------------------------------------------------------------

interface Host {
    readonly resolveShadowRoot?: ((element: Element) => ShadowRoot | null) | undefined;
    readonly locale?: (() => { readonly lang?: string | undefined; readonly dir?: string | undefined }) | undefined;
    readonly attributes?: (() => Record.ReadonlyRecord<string, boolean | string | undefined>) | undefined;
}

interface Options<K extends keyof HTMLElementTagNameMap> {
    readonly tag: `${string}-${string}`;
    readonly surface: K;
    readonly mode: ShadowRootMode;
    readonly css: string;
    readonly host?: Host | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const sheets = new Map<string, CSSStyleSheet>();
const controllers = new WeakMap<Element, AbortController>();
const restoreTargets = new WeakMap<Element, EventTarget>();
const domHost: Host = { resolveShadowRoot: (element) => element.shadowRoot };
const webExtension: Host = {
    resolveShadowRoot: (element) => (element instanceof HTMLElement ? browser.dom.openOrClosedShadowRoot(element) : null),
    locale: () => ({ lang: browser.i18n.getUILanguage(), dir: browser.i18n.getMessage('@@bidi_dir') }),
    attributes: () => ({ 'data-incognito': browser.extension.inIncognitoContext }),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const whenSome = <A>(option: Option.Option<A>, run: (value: A) => void): void => Option.match(option, { onNone: Function.constVoid, onSome: run });
const isFocusable = (target: EventTarget): target is HTMLElement | SVGElement | MathMLElement => target instanceof HTMLElement || target instanceof SVGElement || target instanceof MathMLElement;

const compileSheet = (css: string): CSSStyleSheet =>
    Option.getOrElse(Option.fromUndefinedOr(sheets.get(css)), () => {
        const sheet = new CSSStyleSheet();
        sheet.replaceSync(css);
        sheets.set(css, sheet);
        return sheet;
    });

const deepActive = (root: DocumentOrShadowRoot, resolveShadow: (element: Element) => ShadowRoot | null): Option.Option<Element> =>
    Option.fromNullishOr(root.activeElement).pipe(
        Option.map((active) =>
            Option.fromNullishOr(resolveShadow(active)).pipe(
                Option.flatMap((shadow) => deepActive(shadow, resolveShadow)),
                Option.getOrElse(() => active),
            ),
        ),
    );

const toggleAttr = (element: HTMLElement, name: string, flag: boolean): void => {
    element.toggleAttribute(name, flag);
};

const applyAttributes = (element: HTMLElement, attributes: Record.ReadonlyRecord<string, boolean | string | undefined>): void =>
    Record.toEntries(attributes).forEach(([name, value]) =>
        Option.match(Option.fromUndefinedOr(value), {
            onNone: () => element.removeAttribute(name),
            onSome: (present) => (Predicate.isBoolean(present) ? toggleAttr(element, name, present) : element.setAttribute(name, present)),
        }),
    );

const open = <K extends keyof HTMLElementTagNameMap>({ tag, surface, mode, css, host: adapter = domHost }: Options<K>): HTMLElementTagNameMap[K] => {
    const resolveShadow = adapter.resolveShadowRoot ?? ((element: Element) => element.shadowRoot);
    const host = document.querySelector<HTMLElement>(tag) ?? document.createElement(tag);
    const root = resolveShadow(host) ?? host.attachShadow({ mode });
    const element = root.querySelector(surface) ?? document.createElement(surface);
    const outer = document.activeElement;
    const inner = deepActive(document, resolveShadow);
    const controller = new AbortController();
    const { signal } = controller;
    controllers.get(host)?.abort();
    controllers.set(host, controller);
    root.adoptedStyleSheets = [reset, css].map(compileSheet);
    applyAttributes(element, { popover: 'manual', ...adapter.locale?.(), ...adapter.attributes?.() });
    const setTarget = (target: Option.Option<EventTarget>): void =>
        Option.match(target, {
            onNone: () => {
                restoreTargets.delete(host);
            },
            onSome: (node) => {
                restoreTargets.set(host, node);
            },
        });
    const settle = (): void =>
        whenSome(
            Option.liftPredicate(host, () => !element.matches(':popover-open') && (document.hidden || element.getAnimations().length === 0)),
            (mounted) => {
                controller.abort();
                mounted.remove();
            },
        );
    ['toggle', 'transitionend', 'transitioncancel'].forEach((name) => element.addEventListener(name, settle, { signal }));
    element.addEventListener(
        'beforetoggle',
        (event) =>
            whenSome(
                Option.fromUndefinedOr(restoreTargets.get(host)).pipe(
                    Option.filter(() => event instanceof ToggleEvent && event.newState === 'closed' && document.activeElement === host),
                    Option.filter(isFocusable),
                ),
                (previous) => previous.focus({ preventScroll: true }),
            ),
        { signal },
    );
    whenSome(
        Option.liftPredicate(host, (mounted) => outer !== mounted),
        (mounted) => {
            setTarget(inner);
            mounted.addEventListener('focus', ({ relatedTarget }) => setTarget(relatedTarget === outer || (relatedTarget === null && outer instanceof HTMLIFrameElement) ? inner : Option.fromNullishOr(relatedTarget)), { signal });
        },
    );
    whenSome(
        Option.liftPredicate(element, (node) => !node.isConnected),
        (node) => {
            root.append(node);
            document.documentElement.append(host);
        },
    );
    element.togglePopover(true);
    return element;
};

const close = (element: HTMLElement): void =>
    Option.match(
        Option.liftPredicate(element, (node) => node.isConnected && node.matches(':popover-open')),
        {
            onSome: (node) => node.hidePopover(),
            onNone: () =>
                whenSome(
                    Option.liftPredicate(element.getRootNode(), (node): node is ShadowRoot => node instanceof ShadowRoot),
                    (shadow) => {
                        controllers.get(shadow.host)?.abort();
                        shadow.host.remove();
                    },
                ),
        },
    );

const mount = <K extends keyof HTMLElementTagNameMap>(options: Options<K>): Effect.Effect<HTMLElementTagNameMap[K], never, Scope.Scope> =>
    Effect.acquireRelease(
        Effect.sync(() => open(options)),
        (element) => Effect.sync(() => close(element)),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Overlay = { dom: domHost, webExtension, open, mount } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Overlay };
