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

const sheet = (css: string): CSSStyleSheet => {
    const built = new CSSStyleSheet();
    built.replaceSync(css);
    return built;
};

const removed =
    (host: HTMLElement, surface: HTMLElement) =>
    ({ newState }: ToggleEvent): void => {
        const exiting = surface.getAnimations();
        const left = () => {
            if (newState === 'closed' && !surface.matches(':popover-open') && exiting.every(({ playState }) => playState === 'finished' || playState === 'idle')) {
                host.remove();
            }
        };
        exiting.forEach((animation) => {
            Object.assign(animation, { onfinish: left, oncancel: left });
        });
        left();
    };

const returning =
    (host: HTMLElement, previous: EventTarget | null) =>
    ({ newState }: ToggleEvent): void => {
        if (newState === 'closed' && document.activeElement === host && previous instanceof HTMLElement) {
            previous.focus();
        }
    };

const dismissed = ({ key, currentTarget }: KeyboardEvent): void => {
    if (key === 'Escape' && currentTarget instanceof HTMLElement) {
        currentTarget.hidePopover();
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Overlay = {
    open: <K extends keyof HTMLElementTagNameMap>({ tag, surface, mode, css, lang, dir, zoom }: Placement<K>): HTMLElementTagNameMap[K] => {
        const host = document.querySelector<HTMLElement>(tag) ?? document.createElement(tag);
        const root = browser.dom.openOrClosedShadowRoot(host) ?? host.attachShadow({ mode });
        const element = root.querySelector(surface) ?? document.createElement(surface);
        const entered = (previous: EventTarget | null) => {
            Object.assign(element, { onbeforetoggle: returning(host, previous) });
        };
        root.adoptedStyleSheets = [sheet(reset), sheet(css)];
        Object.assign(element, { popover: 'manual', lang, dir, ontoggle: removed(host, element), onkeydown: dismissed });
        if (!host.isConnected) {
            host.addEventListener('focusin', ({ relatedTarget }) => entered(relatedTarget));
            root.append(element);
            document.documentElement.append(host);
        }
        if (document.activeElement !== host) {
            entered(document.activeElement);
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
    zoom: (tag: Tag, zoom: number): void => document.querySelector<HTMLElement>(tag)?.style.setProperty('--page-zoom', `${zoom}`, 'important'),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Overlay };
