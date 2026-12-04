import { Overlay } from '@rasm/web-overlay';
import stylesheet from '#/toast.css?inline';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TAG = 'mezrab-toast';

// --- [OPERATIONS] ----------------------------------------------------------------------

const toast = ({ text, zoom: factor, share }: { readonly text: string; readonly zoom: number; readonly share?: { readonly url: string; readonly label: string; readonly glyph: string } }): boolean => {
    const output = Overlay.open({ tag: TAG, surface: 'output', mode: 'open', css: stylesheet });
    const label = output.querySelector('span') ?? document.createElement('span');
    const button = output.querySelector('button') ?? document.createElement('button');
    const data = { url: share?.url ?? location.href, ...(document.title === '' ? {} : { title: document.title }) };
    const offer = share !== undefined && 'share' in navigator && 'canShare' in navigator && navigator.canShare(data) ? share : undefined;
    const close = (): void => {
        if (output.isConnected) {
            output.hidePopover();
        }
    };
    zoom(factor);
    label.textContent = text;
    if (offer !== undefined) {
        button.style.setProperty('--glyph', `url("${offer.glyph}")`);
        Object.assign(button, {
            ariaLabel: offer.label,
            onclick: () => {
                output.getAnimations().forEach((animation) => animation.pause());
                navigator.share(data).then(close).catch(close);
            },
        });
    }
    output.replaceChildren(label, ...(offer === undefined ? [] : [button]));
    Object.assign(output, { ariaLive: 'off', onanimationend: close });
    output
        .getAnimations()
        .filter((animation) => animation instanceof CSSAnimation)
        .forEach((animation) => {
            Object.assign(animation, { currentTime: 0 });
        });
    output.ariaNotify(text);
    return output.matches(':popover-open');
};

const zoom = (factor: number): void => Overlay.zoom(TAG, factor);

// --- [EXPORTS] -------------------------------------------------------------------------

export { toast, zoom };
