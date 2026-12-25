import { emitFiles } from '@rasm/vite/emit-files';
import { Record } from 'effect';
import { PdfjsAssets } from '#/viewer/pdfjs-assets';

// --- [COMPOSITION] ---------------------------------------------------------------------

const pdfViewerAssets = emitFiles({ files: Record.values(PdfjsAssets.folders).map((folder) => ({ root: new URL('.', import.meta.resolve('pdfjs-dist/package.json')), include: [`${folder}/*`], dest: PdfjsAssets.base })), mimeTypes: { icc: 'application/vnd.iccprofile' } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { pdfViewerAssets };
