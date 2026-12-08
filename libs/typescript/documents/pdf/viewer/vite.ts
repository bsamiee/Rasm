import { emitFiles } from '@rasm/vite/emit-files';
import { Record } from 'effect';
import { Assets } from '#/viewer/assets';

// --- [COMPOSITION] ---------------------------------------------------------------------

const pdfjs = emitFiles.plugin({ root: new URL('.', import.meta.resolve('pdfjs-dist/package.json')), include: Record.values(Assets.folders).map((folder) => `${folder}/*`), dest: Assets.base, mimeTypes: { icc: 'application/vnd.iccprofile' } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { pdfjs };
