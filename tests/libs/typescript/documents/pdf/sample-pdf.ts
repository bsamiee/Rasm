import { PDF, type PDFPage } from '@libpdf/core';
import { PdfDocument } from '@rasm/pdf/document';
import { Effect } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const samplePdf = (...pages: readonly { readonly width?: number; readonly height?: number; readonly lines?: readonly string[]; readonly draw?: (page: PDFPage) => void }[]) =>
    Effect.promise(() => {
        const pdf = PDF.create();
        pages.forEach(({ width = 612, height = 792, lines = [], draw }) => {
            const page = pdf.addPage({ width, height });
            lines.forEach((line, row) => page.drawText(line, { x: 72, y: height - 72 - 24 * row }));
            draw?.(page);
        });
        return pdf.save();
    }).pipe(Effect.flatMap((bytes) => PdfDocument.open(bytes)));

// --- [EXPORTS] -------------------------------------------------------------------------

export { samplePdf };
