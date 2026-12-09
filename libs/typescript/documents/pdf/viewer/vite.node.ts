import { emitFiles } from '@rasm/vite/emit-files';
import { Record } from 'effect';
import { PdfjsAssets } from '#/viewer/pdfjs-assets';

// --- [COMPOSITION] ---------------------------------------------------------------------

const pdfViewerAssets = emitFiles.plugin({ root: new URL('.', import.meta.resolve('pdfjs-dist/package.json')), include: Record.values(PdfjsAssets.folders).map((folder) => `${folder}/*`), dest: PdfjsAssets.base, mimeTypes: { icc: 'application/vnd.iccprofile' } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { pdfViewerAssets };
