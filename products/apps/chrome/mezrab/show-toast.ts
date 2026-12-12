import { ContentUi } from '@rasm/web-extension/content-ui';
import { Array, Function, Option, UndefinedOr } from 'effect';
import stylesheet from '#/toast.css?inline';

// --- [OPERATIONS] ----------------------------------------------------------------------

const showToast = ({ text, zoom, share }: { readonly text: string; readonly zoom: number; readonly share?: { readonly url: string; readonly label: string; readonly glyph: string } }): boolean =>
    Option.match(ContentUi.open({ tag: 'mezrab-toast', surface: 'output', mode: 'open', css: stylesheet, zoom }), {
        onNone: () => false,
        onSome: ({ surface }) => {
            const label = surface.querySelector('span') ?? document.createElement('span');
            const data = { url: share?.url ?? location.href, ...(document.title === '' ? {} : { title: document.title }) };
            const offer = share !== undefined && 'share' in navigator && 'canShare' in navigator && navigator.canShare(data) ? share : undefined;
            const hide = (): void => ContentUi.close(surface);
            label.textContent = text;
            surface.replaceChildren(
                label,
                ...Array.fromNullishOr(
                    UndefinedOr.map(offer, (offered) => {
                        const button = surface.querySelector('button') ?? document.createElement('button');
                        button.style.setProperty('--glyph', `url("${offered.glyph}")`);
                        return Object.assign(button, {
                            ariaLabel: offered.label,
                            onclick: () => {
                                surface.getAnimations().forEach((animation) => animation.pause());
                                navigator.share(data).finally(hide).catch(Function.constVoid);
                            },
                        } satisfies Partial<HTMLButtonElement>);
                    }),
                ),
            );
            Object.assign(surface, {
                ariaLive: 'off',
                onanimationend: hide,
                onkeydown: ({ key }) => {
                    if (key === 'Escape') {
                        hide();
                    }
                },
            } satisfies Partial<HTMLOutputElement>);
            surface
                .getAnimations()
                .filter((animation) => animation instanceof CSSAnimation)
                .forEach((animation) => {
                    Object.assign(animation, { currentTime: 0 });
                });
            surface.ariaNotify(text);
            return surface.matches(':popover-open');
        },
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { showToast };
