import { ContentUi } from '@rasm/web-extension/content-ui';
import stylesheet from '#/toast.css?inline';

// --- [OPERATIONS] ----------------------------------------------------------------------

const showToast = ({ text, zoom, share }: { readonly text: string; readonly zoom: number; readonly share?: { readonly url: string; readonly label: string; readonly glyph: string } }): boolean => {
    const output = ContentUi.open({ tag: 'mezrab-toast', surface: 'output', mode: 'open', css: stylesheet, zoom }).surface;
    const label = output.querySelector('span') ?? document.createElement('span');
    const button = output.querySelector('button') ?? document.createElement('button');
    const data = { url: share?.url ?? location.href, ...(document.title === '' ? {} : { title: document.title }) };
    const offer = share !== undefined && 'share' in navigator && 'canShare' in navigator && navigator.canShare(data) ? share : undefined;
    const hide = (): void => output.hidePopover();
    label.textContent = text;
    if (offer !== undefined) {
        button.style.setProperty('--glyph', `url("${offer.glyph}")`);
        Object.assign(button, {
            ariaLabel: offer.label,
            onclick: () => {
                output.getAnimations().forEach((animation) => animation.pause());
                navigator.share(data).then(hide).catch(hide);
            },
        } satisfies Partial<HTMLButtonElement>);
    }
    output.replaceChildren(label, ...(offer === undefined ? [] : [button]));
    Object.assign(output, {
        ariaLive: 'off',
        onanimationend: hide,
        onkeydown: ({ key }) => {
            if (key === 'Escape') {
                hide();
            }
        },
    } satisfies Partial<HTMLOutputElement>);
    output
        .getAnimations()
        .filter((animation) => animation instanceof CSSAnimation)
        .forEach((animation) => {
            Object.assign(animation, { currentTime: 0 });
        });
    output.ariaNotify(text);
    return output.matches(':popover-open');
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { showToast };
