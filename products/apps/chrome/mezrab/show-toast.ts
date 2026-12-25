import { ExtensionOverlay } from '@rasm/web-extension/overlay';
import { Array, Function, Option, UndefinedOr } from 'effect';
import stylesheet from '#/toast.css?inline';

// --- [OPERATIONS] ----------------------------------------------------------------------

const showToast = ({ text, zoom, share }: { readonly text: string; readonly zoom: number; readonly share?: { readonly url: string; readonly label: string; readonly glyph: string } }): boolean =>
    Option.exists(ExtensionOverlay.open({ tag: 'mezrab-toast', popover: 'output', mode: 'open', css: stylesheet, zoom }), (toast) => {
        const { popover } = toast;
        const label = popover.querySelector('span') ?? document.createElement('span');
        const { title } = document;
        const data = { url: share?.url ?? location.href, ...(title !== '' && { title }) };
        const offer = share !== undefined && 'share' in navigator && 'canShare' in navigator && navigator.canShare(data) ? share : undefined;
        const hide = (): void => toast.close();
        label.textContent = text;
        popover.replaceChildren(
            label,
            ...Array.fromNullishOr(
                UndefinedOr.map(offer, (offered) => {
                    const button = popover.querySelector('button') ?? document.createElement('button');
                    button.style.setProperty('--glyph', `url("${offered.glyph}")`);
                    return Object.assign(button, {
                        ariaLabel: offered.label,
                        onclick: () => {
                            popover.getAnimations().forEach((animation) => animation.pause());
                            navigator.share(data).finally(hide).catch(Function.constVoid);
                        },
                    } satisfies Partial<HTMLButtonElement>);
                }),
            ),
        );
        Object.assign(popover, { ariaLive: 'off', onanimationend: hide, onkeydown: ({ key }): void => (key === 'Escape' ? hide() : undefined) } satisfies Partial<HTMLOutputElement>);
        popover
            .getAnimations()
            .filter((animation) => animation instanceof CSSAnimation)
            .forEach((animation) => {
                Object.assign(animation, { currentTime: 0 });
            });
        popover.ariaNotify(text);
        return popover.matches(':popover-open');
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { showToast };
