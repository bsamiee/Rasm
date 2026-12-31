import { ExtensionOverlay } from '@rasm/web-extension/overlay';
import { Option } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const { dataset } = document.documentElement;

Option.match(ExtensionOverlay.open({ tag: 'drawing-overlay', popover: 'output', mode: 'open', css: '', zoom: 1 }), {
    onNone: () => Object.assign(dataset, { overlay: 'none' }),
    onSome: (overlay) => {
        Object.assign(dataset, { overlay: 'open' });
        Object.assign(overlay.popover, { textContent: 'Close overlay' });
        overlay.popover.addEventListener('click', () => overlay.close());
        browser.runtime.onMessage.addListener(({ pageZoom }: { readonly pageZoom: number }) => {
            Object.assign(dataset, { tabZoom: pageZoom, popoverZoom: overlay.popover.style.getPropertyValue('--page-zoom') });
        });
    },
});
