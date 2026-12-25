import { ContentUi } from '@rasm/web-extension/content-ui';
import { Option } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const { dataset } = document.documentElement;
Option.match(ContentUi.open({ tag: 'drawing-overlay', surface: 'output', mode: 'open', css: '', zoom: 1 }), {
    onNone: () => Object.assign(dataset, { overlay: 'none' }),
    onSome: (ui) => {
        Object.assign(dataset, { overlay: 'open' });
        Object.assign(ui.surface, { textContent: 'Close overlay' });
        ui.surface.addEventListener('click', () => ui.close());
        browser.runtime.onMessage.addListener(({ pageZoom }: { readonly pageZoom: number }) => {
            Object.assign(dataset, { tabZoom: pageZoom, surfaceZoom: ui.surface.style.getPropertyValue('--page-zoom') });
        });
    },
});
