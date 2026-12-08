import { emitFiles } from '@rasm/vite/emit-files';

// --- [COMPOSITION] ---------------------------------------------------------------------

const pdfjs = () => emitFiles.fromPackage({ specifier: 'pdfjs-dist', include: ['cmaps/*', 'iccs/*', 'standard_fonts/*', 'wasm/*'], dest: 'pdfjs', mimeTypes: { icc: 'application/vnd.iccprofile' } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { pdfjs };
