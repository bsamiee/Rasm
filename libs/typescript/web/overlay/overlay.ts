import reset from '#/overlay.css?inline';

// --- [TYPES] ---------------------------------------------------------------------------

type Tag = `${string}-${string}`;

// --- [OPERATIONS] ----------------------------------------------------------------------

const removed = (host: HTMLElement, surface: HTMLElement) => (): Promise<void> | undefined => {
    const exiting = document.hidden ? [] : surface.getAnimations().flatMap(({ playState, finished }) => (playState === 'finished' ? [] : [finished]));
    if (exiting.length === 0 && !surface.matches(':popover-open')) {
        host.remove();
    }
    return exiting.length === 0 ? undefined : Promise.allSettled(exiting).then(removed(host, surface));
};

const focused = ({ activeElement }: DocumentOrShadowRoot): Element | null => {
    const root = activeElement instanceof HTMLElement ? browser.dom.openOrClosedShadowRoot(activeElement) : null;
    return root === null ? activeElement : (focused(root) ?? activeElement);
};

const returning =
    (host: HTMLElement, previous: EventTarget | null) =>
    ({ newState }: ToggleEvent): void => {
        if (newState === 'closed' && document.activeElement === host && (previous instanceof HTMLElement || previous instanceof SVGElement || previous instanceof MathMLElement)) {
            previous.focus({ preventScroll: true });
        }
    };

// --- [COMPOSITION] ---------------------------------------------------------------------

const Overlay = {
    open: <K extends keyof HTMLElementTagNameMap>({ tag, surface, mode, css }: { readonly tag: Tag; readonly surface: K; readonly mode: ShadowRootMode; readonly css: string }): HTMLElementTagNameMap[K] => {
        const host = document.querySelector<HTMLElement>(tag) ?? document.createElement(tag);
        const root = browser.dom.openOrClosedShadowRoot(host) ?? host.attachShadow({ mode });
        const element = root.querySelector(surface) ?? document.createElement(surface);
        const outer = document.activeElement;
        const inner = focused(document);
        const returned = (previous: EventTarget | null): void => {
            Object.assign(element, { onbeforetoggle: returning(host, previous) } satisfies Partial<HTMLElement>);
        };
        root.adoptedStyleSheets = [reset, css].map((text) => {
            const sheet = new CSSStyleSheet();
            sheet.replaceSync(text);
            return sheet;
        });
        Object.assign(element, {
            popover: 'manual',
            lang: browser.i18n.getUILanguage(),
            dir: browser.i18n.getMessage('@@bidi_dir'),
            ontoggle: removed(host, element),
            onkeydown: ({ key }) => {
                if (key === 'Escape') {
                    element.hidePopover();
                }
            },
        } satisfies Partial<HTMLElement>);
        element.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
        if (!element.isConnected) {
            root.append(element);
            document.documentElement.append(host);
        }
        if (outer !== host) {
            const framed = outer instanceof HTMLIFrameElement;
            returned(inner);
            Object.assign(host, { onfocus: ({ relatedTarget }) => returned(relatedTarget === outer || (relatedTarget === null && framed) ? inner : relatedTarget) } satisfies Partial<HTMLElement>);
        }
        element.togglePopover(true);
        return element;
    },
    zoom: (tag: Tag, zoom: number): void => document.querySelector<HTMLElement>(tag)?.style.setProperty('--page-zoom', `${zoom}`, 'important'),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Overlay };
