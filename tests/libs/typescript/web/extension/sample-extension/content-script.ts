import { ExtensionOverlay } from '@rasm/web-extension/overlay';
import { Option } from 'effect';
import manifest from '#/sample-extension/manifest.json' with { type: 'json' };

// --- [ENTRY_POINTS] --------------------------------------------------------------------

document.addEventListener('annotate', () => {
    Option.getOrThrow(ExtensionOverlay.open({ tag: 'drawing-note', popover: 'div', mode: 'open', css: '[popover] { box-sizing: border-box; inline-size: 300px; }' })).popover.append('Note');
});

Object.assign(document.documentElement.dataset, { extension: manifest.name });
