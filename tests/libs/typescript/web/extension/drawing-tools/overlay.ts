import { ContentUi } from '@rasm/web-extension/content-ui';
import { Option } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const { dataset } = document.documentElement;
Option.match(ContentUi.open({ tag: 'drawing-overlay', surface: 'output', mode: 'open', css: '', zoom: 1 }), {
    onNone: () => Object.assign(dataset, { overlay: 'none' }),
    onSome: ({ surface }) => {
        Object.assign(dataset, { overlay: 'open' });
        Object.assign(surface, { textContent: 'Close overlay' });
        surface.addEventListener('click', () => ContentUi.close(surface));
        browser.runtime.onMessage.addListener(({ pageZoom }: { readonly pageZoom: number }) => {
            Object.assign(dataset, { tabZoom: pageZoom, surfaceZoom: surface.style.getPropertyValue('--page-zoom') });
        });
    },
});
