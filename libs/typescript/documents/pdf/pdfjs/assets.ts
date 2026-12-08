import type { DocumentInitParameters } from 'pdfjs-dist/types/src/display/api.js';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PdfjsAssets = {
    base: 'pdfjs',
    folders: { cMapUrl: 'cmaps', iccUrl: 'iccs', standardFontDataUrl: 'standard_fonts', wasmUrl: 'wasm' },
} as const satisfies { readonly base: string; readonly folders: { readonly [K in keyof DocumentInitParameters]?: string } };

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfjsAssets };
