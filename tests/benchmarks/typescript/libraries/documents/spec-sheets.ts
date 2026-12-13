import { hash } from 'node:crypto';
import { PDF, rgb } from '@libpdf/core';
import { Array, Effect } from 'effect';
import type { RandomSource } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

const SpecSheets = {
    build: Effect.fnUntraced(function* (pages: number, random: RandomSource) {
        const source = random.fork(`${pages}p`);
        const sheets = Array.makeBy(pages, (pageIndex) =>
            Array.makeBy(8, (row) => {
                const code = source.int(1000, 9999);
                const section = `S${pageIndex + 1}.${row + 1}`;
                return [`${section} L${code} steel gauge`, `${section} R${code + 7} detail note`];
            }),
        );
        const pdf = PDF.create();
        sheets.forEach((rows) => {
            const page = pdf.addPage({ width: 595, height: 842 });
            page.drawRectangle({ x: 36, y: 36, width: 523, height: 770, borderColor: rgb(0.2, 0.2, 0.2), borderWidth: 0.75 });
            page.drawRectangle({ x: 48, y: 740, width: 499, height: 48, color: rgb(0.15, 0.35, 0.65), opacity: 0.35 });
            rows.forEach((columns, row) => {
                const y = 700 - row * 66;
                page.drawRectangle({ x: 48, y: y - 12, width: 499, height: 40, borderColor: rgb(0.2, 0.2, 0.2), borderWidth: 0.4 });
                columns.forEach((line, column) => page.drawText(line, { x: 56 + column * 248, y, size: 10, color: rgb(0, 0, 0) }));
            });
        });
        return { bytes: yield* Effect.promise(() => pdf.save()), text: sheets.map((rows) => rows.flat().join(' ')) };
    }),
    digest: (lines: readonly string[]) => hash('sha256', lines.join(' ').trim().split(/\s+/u).toSorted().join(' ')),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SpecSheets };
