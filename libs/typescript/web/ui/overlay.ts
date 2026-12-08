import { Effect, Function, Match, Option, Predicate, Record, type Scope } from 'effect';
import reset from '#/overlay.css?inline';

// --- [TYPES] ---------------------------------------------------------------------------

interface Host {
    readonly resolveShadowRoot: (element: Element) => ShadowRoot | null;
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
const restoreTargets = new WeakMap<Element, Option.Option<EventTarget>>();
const dom: Host = { resolveShadowRoot: (element) => element.shadowRoot };
const webExtension: Host = {
    resolveShadowRoot: (element) => (element instanceof HTMLElement ? browser.dom.openOrClosedShadowRoot(element) : null),
    attributes: () => ({ lang: browser.i18n.getUILanguage(), dir: browser.i18n.getMessage('@@bidi_dir'), 'data-incognito': browser.extension.inIncognitoContext }),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const whenSome = <A>(option: Option.Option<A>, run: (value: A) => void): void => Option.match(option, { onNone: Function.constVoid, onSome: run });

const deepActive = (root: DocumentOrShadowRoot, resolveShadowRoot: Host['resolveShadowRoot']): Option.Option<Element> =>
    Option.fromNullishOr(root.activeElement).pipe(
        Option.map((active) =>
            Option.fromNullishOr(resolveShadowRoot(active)).pipe(
                Option.flatMap((shadow) => deepActive(shadow, resolveShadowRoot)),
                Option.getOrElse(() => active),
            ),
        ),
    );

const open = <K extends keyof HTMLElementTagNameMap>({ tag, surface, mode, css, host: { resolveShadowRoot, attributes } = dom }: Options<K>): HTMLElementTagNameMap[K] => {
    const host = document.querySelector<HTMLElement>(tag) ?? document.createElement(tag);
    const root = resolveShadowRoot(host) ?? host.attachShadow({ mode });
    const element = root.querySelector(surface) ?? document.createElement(surface);
    const outer = document.activeElement;
    const inner = deepActive(document, resolveShadowRoot);
    const controller = new AbortController();
    const { signal } = controller;
    controllers.get(host)?.abort();
    controllers.set(host, controller);
    root.adoptedStyleSheets = [reset, css].map((text) =>
        Option.getOrElse(Option.fromUndefinedOr(sheets.get(text)), () => {
            const sheet = new CSSStyleSheet();
            sheet.replaceSync(text);
            sheets.set(text, sheet);
            return sheet;
        }),
    );
    Record.toEntries({ popover: 'manual', ...attributes?.() }).forEach(([name, value]) => {
        Match.value(value).pipe(
            Match.when(Predicate.isUndefined, () => element.removeAttribute(name)),
            Match.when(Predicate.isBoolean, (flag) => element.toggleAttribute(name, flag)),
            Match.orElse((text) => element.setAttribute(name, text)),
        );
    });
    ['toggle', 'transitionend', 'transitioncancel'].forEach((name) => {
        element.addEventListener(
            name,
            () =>
                whenSome(
                    Option.liftPredicate(host, () => !element.matches(':popover-open') && (document.hidden || element.getAnimations().length === 0)),
                    (mounted) => {
                        controller.abort();
                        mounted.remove();
                    },
                ),
            { signal },
        );
    });
    element.addEventListener(
        'beforetoggle',
        (event) =>
            whenSome(
                (restoreTargets.get(host) ?? Option.none()).pipe(
                    Option.filter(() => event instanceof ToggleEvent && event.newState === 'closed' && document.activeElement === host),
                    Option.filter((target) => target instanceof HTMLElement || target instanceof SVGElement || target instanceof MathMLElement),
                ),
                (previous) => previous.focus({ preventScroll: true }),
            ),
        { signal },
    );
    whenSome(
        Option.liftPredicate(host, (mounted) => outer !== mounted),
        (mounted) => {
            restoreTargets.set(mounted, inner);
            mounted.addEventListener(
                'focus',
                ({ relatedTarget }) => {
                    restoreTargets.set(mounted, relatedTarget === outer || (relatedTarget === null && outer instanceof HTMLIFrameElement) ? inner : Option.fromNullishOr(relatedTarget));
                },
                { signal },
            );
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

const mount = <K extends keyof HTMLElementTagNameMap>(options: Options<K>): Effect.Effect<HTMLElementTagNameMap[K], never, Scope.Scope> =>
    Effect.acquireRelease(
        Effect.sync(() => open(options)),
        (element) =>
            Effect.sync(() => {
                Match.value(element.getRootNode()).pipe(
                    Match.when(
                        () => element.isConnected && element.matches(':popover-open'),
                        () => element.hidePopover(),
                    ),
                    Match.when(Match.instanceOf(ShadowRoot), (shadow) => {
                        controllers.get(shadow.host)?.abort();
                        shadow.host.remove();
                    }),
                    Match.option,
                );
            }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Overlay = { dom, webExtension, open, mount } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Overlay };
