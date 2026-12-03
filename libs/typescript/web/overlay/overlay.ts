import reset from '#/overlay.css?inline';

// --- [TYPES] ---------------------------------------------------------------------------

type Tag = `${string}-${string}`;
interface Placement<K extends keyof HTMLElementTagNameMap> {
    readonly tag: Tag;
    readonly surface: K;
    readonly mode: ShadowRootMode;
    readonly css: string;
    readonly lang: string;
    readonly dir: string;
    readonly zoom: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const removed = (host: HTMLElement, surface: HTMLElement) => (): Promise<void> | undefined => {
    const exiting = surface.getAnimations().flatMap(({ playState, finished }) => (playState === 'finished' ? [] : [finished]));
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
    open: <K extends keyof HTMLElementTagNameMap>({ tag, surface, mode, css, lang, dir, zoom }: Placement<K>): HTMLElementTagNameMap[K] => {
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
            lang,
            dir,
            ontoggle: removed(host, element),
            onkeydown: ({ key }) => {
                if (key === 'Escape') {
                    element.hidePopover();
                }
            },
        } satisfies Partial<HTMLElement>);
        if (!element.isConnected) {
            root.append(element);
            document.documentElement.append(host);
        }
        if (outer !== host) {
            const framed = outer instanceof HTMLIFrameElement;
            returned(inner);
            Object.assign(host, { onfocus: ({ relatedTarget }) => returned(relatedTarget === outer || (relatedTarget === null && framed) ? inner : relatedTarget) } satisfies Partial<HTMLElement>);
        }
        Overlay.zoom(tag, zoom);
        element.togglePopover(true);
        return element;
    },
    surface: (tag: Tag): HTMLElement | undefined => {
        const host = document.querySelector<HTMLElement>(tag);
        return (host && browser.dom.openOrClosedShadowRoot(host))?.querySelector<HTMLElement>('[popover]') ?? undefined;
    },
    close: (tag: Tag): void => Overlay.surface(tag)?.hidePopover(),
    remove: (tag: Tag): void => {
        Overlay.close(tag);
        document.querySelector(tag)?.remove();
    },
    zoom: (tag: Tag, zoom: number): void => document.querySelector<HTMLElement>(tag)?.style.setProperty('--page-zoom', `${zoom}`, 'important'),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Overlay };
