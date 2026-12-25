import { ExtensionOverlay } from '@rasm/web-extension/overlay';
import { Array, Function, Option } from 'effect';
import css from '#/show-toast.css?inline';

// --- [OPERATIONS] ----------------------------------------------------------------------

const showToast = ({ text, zoom, share }: { readonly text: string; readonly zoom: number; readonly share?: { readonly url: string; readonly label: string; readonly icon: string } }): boolean =>
    Option.exists(ExtensionOverlay.open({ tag: 'mezrab-toast', popover: 'output', mode: 'open', css, zoom }), (toast) => {
        const { popover } = toast;
        const { title } = document;
        const hide = (): void => toast.close();
        const label = popover.querySelector('span') ?? document.createElement('span');
        const buttons = Array.fromNullishOr(share)
            .map(({ url, ...appearance }) => ({ ...appearance, data: { url, ...(title !== '' && { title }) } }))
            .filter(({ data }) => 'canShare' in navigator && navigator.canShare(data))
            .map(({ data, icon, label: ariaLabel }) => {
                const button = popover.querySelector('button') ?? document.createElement('button');
                button.style.setProperty('--icon-mask', `url("${icon}")`);
                return Object.assign(button, {
                    ariaLabel,
                    onclick: () => {
                        popover.getAnimations().forEach((animation) => animation.pause());
                        navigator.share(data).finally(hide).catch(Function.constVoid);
                    },
                } satisfies Partial<HTMLButtonElement>);
            });
        label.textContent = text;
        const children: readonly Element[] = [label, ...buttons];
        [...popover.children].filter((element) => !children.includes(element)).forEach((element) => element.remove());
        popover.append(...children.filter((element) => element.parentElement === null));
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
