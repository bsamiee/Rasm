import { PDF, type PDFPage, rgb } from '@libpdf/core';
import { Effect, Function, Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const buildPdf = (
    pages: readonly {
        readonly width?: number;
        readonly height?: number;
        readonly lines?: readonly { readonly text: string; readonly x: number; readonly y: number; readonly size?: number }[];
        readonly draw?: (page: PDFPage) => void;
    }[],
): Effect.Effect<Uint8Array> =>
    Effect.promise(() => {
        const pdf = PDF.create();
        pages.forEach(({ width = 612, height = 792, lines = [], draw }) => {
            const page = pdf.addPage({ width, height });
            lines.forEach(({ text, x, y, size = 12 }) => {
                page.drawText(text, { x, y, size, color: rgb(0, 0, 0) });
            });
            Option.match(Option.fromUndefinedOr(draw), { onNone: Function.constVoid, onSome: (paint) => paint(page) });
        });
        return pdf.save();
    });

const singlePage = (text: string, size: { readonly width?: number; readonly height?: number } = {}): Effect.Effect<Uint8Array> => buildPdf([{ ...size, lines: [{ text, x: 72, y: (size.height ?? 792) - 72 }] }]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Fixtures = { buildPdf, singlePage } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Fixtures };
