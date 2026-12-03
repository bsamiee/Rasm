import { Overlay } from '@rasm/web-overlay';
import stylesheet from '#/toast.css?inline';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TAG = 'mezrab-toast';

// --- [OPERATIONS] ----------------------------------------------------------------------

const toast = ({ text, lang, dir, zoom: factor, share }: { readonly text: string; readonly lang: string; readonly dir: string; readonly zoom: number; readonly share?: { readonly url: string; readonly label: string; readonly glyph: string } }): boolean => {
    const output = Overlay.open({ tag: TAG, surface: 'output', mode: 'open', css: stylesheet, lang, dir });
    const label = output.querySelector('span') ?? document.createElement('span');
    const button = output.querySelector('button') ?? document.createElement('button');
    const data = { url: share?.url ?? location.href, ...(document.title === '' ? {} : { title: document.title }) };
    const offer = share !== undefined && 'share' in navigator && 'canShare' in navigator && navigator.canShare(data) ? share : undefined;
    zoom(factor);
    label.textContent = text;
    if (offer !== undefined) {
        button.style.setProperty('--glyph', `url("${offer.glyph}")`);
        Object.assign(button, {
            ariaLabel: offer.label,
            onclick: () => {
                output.getAnimations().forEach((animation) => animation.pause());
                navigator
                    .share(data)
                    .then(() => Overlay.close(TAG))
                    .catch(() => Overlay.close(TAG));
            },
        });
    }
    output.replaceChildren(label, ...(offer === undefined ? [] : [button]));
    Object.assign(output, { ariaLive: 'off', onanimationend: () => Overlay.close(TAG) });
    output.toggleAttribute('data-incognito', browser.extension.inIncognitoContext);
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
