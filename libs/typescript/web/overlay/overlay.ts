import reset from '#/overlay.css?inline';

// --- [OPERATIONS] ----------------------------------------------------------------------

const focused = ({ activeElement }: DocumentOrShadowRoot): Element | null => {
    const root = activeElement instanceof HTMLElement ? browser.dom.openOrClosedShadowRoot(activeElement) : null;
    return root === null ? activeElement : (focused(root) ?? activeElement);
};

const overlay = <K extends keyof HTMLElementTagNameMap>({ tag, surface, mode, css }: { readonly tag: `${string}-${string}`; readonly surface: K; readonly mode: ShadowRootMode; readonly css: string }): HTMLElementTagNameMap[K] => {
    const host = document.querySelector<HTMLElement>(tag) ?? document.createElement(tag);
    const root = browser.dom.openOrClosedShadowRoot(host) ?? host.attachShadow({ mode });
    const element = root.querySelector(surface) ?? document.createElement(surface);
    const outer = document.activeElement;
    const inner = focused(document);
    const settled = (): void => {
        if (!element.matches(':popover-open') && (document.hidden || element.getAnimations().length === 0)) {
            host.remove();
        }
    };
    const returning =
        (previous: EventTarget | null) =>
        ({ newState }: ToggleEvent): void => {
            if (newState === 'closed' && document.activeElement === host && (previous instanceof HTMLElement || previous instanceof SVGElement || previous instanceof MathMLElement)) {
                previous.focus({ preventScroll: true });
            }
        };
    root.adoptedStyleSheets = [reset, css].map((text) => {
        const sheet = new CSSStyleSheet();
        sheet.replaceSync(text);
        return sheet;
    });
    Object.assign(element, { popover: 'manual', lang: browser.i18n.getUILanguage(), dir: browser.i18n.getMessage('@@bidi_dir'), ontoggle: settled, ontransitionend: settled, ontransitioncancel: settled } satisfies Partial<HTMLElement>);
    element.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
    if (!element.isConnected) {
        root.append(element);
        document.documentElement.append(host);
    }
    if (outer !== host) {
        Object.assign(element, { onbeforetoggle: returning(inner) } satisfies Partial<HTMLElement>);
        Object.assign(host, {
            onfocus: ({ relatedTarget }) => {
                Object.assign(element, { onbeforetoggle: returning(relatedTarget === outer || (relatedTarget === null && outer instanceof HTMLIFrameElement) ? inner : relatedTarget) } satisfies Partial<HTMLElement>);
            },
        } satisfies Partial<HTMLElement>);
    }
    element.togglePopover(true);
    return element;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { overlay };
