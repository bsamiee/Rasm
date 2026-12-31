import { ExtensionOverlay } from '@rasm/web-extension/overlay';
import { Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const openFrame = ({ css, ...page }: { readonly css: string } & Pick<HTMLIFrameElement, 'src' | 'title'>): boolean => {
    const tag = `command-bar-${browser.runtime.id}` as const;
    const canEmbed = document.hasFocus() && document.contentType === 'text/html' && !(document.fullscreenElement instanceof HTMLVideoElement);
    return (
        ExtensionOverlay.close(tag) ||
        (canEmbed &&
            Option.exists(ExtensionOverlay.open({ tag, popover: 'div', css, deferred: true }), (overlay) => {
                overlay.popover.toggleAttribute('data-scheme', true);
                return overlay.embed(page).isConnected;
            }))
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { openFrame };
