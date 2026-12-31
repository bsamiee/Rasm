import { ExtensionOverlay } from '@rasm/web-extension/overlay';
import { Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const openFrame = ({ css, ...frame }: { readonly css: string } & Pick<HTMLIFrameElement, 'src' | 'title'>): boolean => {
    const tag = `command-bar-${browser.runtime.id}` as const;
    return ExtensionOverlay.close(tag) || Option.isSome(ExtensionOverlay.open({ tag, popover: 'div', css, frame }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { openFrame };
