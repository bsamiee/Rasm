import { ExtensionOverlay } from '@rasm/web-extension/overlay';
import { Option } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const TAG = 'rahi-bar';

// --- [OPERATIONS] ----------------------------------------------------------------------

const openFrame = ({ css, ...page }: { readonly css: string } & Pick<HTMLIFrameElement, 'src' | 'title'>): boolean => ExtensionOverlay.close(TAG) || (document.hasFocus() && Option.exists(ExtensionOverlay.open({ tag: TAG, popover: 'div', css, deferred: true }), (overlay) => overlay.embed(page).isConnected));

// --- [EXPORTS] -------------------------------------------------------------------------

export { openFrame };
