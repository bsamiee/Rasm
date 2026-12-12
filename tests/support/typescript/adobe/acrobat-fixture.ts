import { hash } from 'node:crypto';
import { Array, Cause, Effect, FileSystem, Number } from 'effect';
import { FixtureCache } from '#/adobe/fixture-cache';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEED = 42;
const SPECS = {
    forms5p: { pages: 5, rowsPerPage: 10, annotsPerPage: 5, seed: SEED },
    forms50p: { pages: 50, rowsPerPage: 10, annotsPerPage: 5, seed: SEED },
} as const;
const TEXT_ENCODER = new TextEncoder();

// --- [OPERATIONS] ----------------------------------------------------------------------

const pad2 = (value: number): string => String(value).padStart(2, '0');
const refs = (ids: readonly number[]): string => ids.map((id) => `${id} 0 R`).join(' ');

const AcrobatFixture = {
    build: Effect.fn('AcrobatFixture.build')(function* (kind: keyof typeof SPECS) {
        const spec = SPECS[kind];
        const { pages, rowsPerPage, annotsPerPage, seed } = spec;
        const catalog = 1;
        const pageTree = 2;
        const font = 3;
        const outlines = 4;
        const form = 5;
        const objectsPerPage = 4 + rowsPerPage * 2 + annotsPerPage;
        const pageId = (index: number) => form + 1 + index * objectsPerPage;
        const pagesOf = Array.makeBy(pages, pageId);
        const objects = [
            `<< /Type /Catalog /Pages ${pageTree} 0 R /AcroForm ${form} 0 R /Outlines ${outlines} 0 R >>`,
            `<< /Type /Pages /Kids [${refs(pagesOf)}] /Count ${pages} >>`,
            '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
            `<< /Type /Outlines /First ${pageId(0) + 3} 0 R /Last ${pageId(pages - 1) + 3} 0 R /Count ${pages} >>`,
            `<< /Fields [${refs(pagesOf.map((id) => id + 2))}] /DR << /Font << /Helv ${font} 0 R >> >> /DA (/Helv 10 Tf 0 g) /NeedAppearances true >>`,
            ...pagesOf.flatMap((page, pageIdx) => {
                const pageNum = pageIdx + 1;
                const content = page + 1;
                const group = page + 2;
                const bookmark = page + 3;
                const rowIds = Array.makeBy(rowsPerPage, (i) => page + 4 + i * 2);
                const annotIds = Array.makeBy(annotsPerPage, (i) => page + 4 + rowsPerPage * 2 + i);
                const stream = `BT /F1 12 Tf 72 764 Td (Adobe Benchmark Form Page ${pad2(pageNum)} / ${pad2(pages)}) Tj ET`;
                const prior = pageIdx > 0 ? ` /Prev ${bookmark - objectsPerPage} 0 R` : '';
                const next = pageIdx + 1 < pages ? ` /Next ${bookmark + objectsPerPage} 0 R` : '';
                return [
                    `<< /Type /Page /Parent ${pageTree} 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 ${font} 0 R >> >> /Contents ${content} 0 R /Annots [${refs([...rowIds.map(Number.increment), ...annotIds])}] >>`,
                    `<< /Length ${TEXT_ENCODER.encode(stream).byteLength} >>\nstream\n${stream}\nendstream`,
                    `<< /T (Page${pad2(pageNum)}) /Kids [${refs(rowIds)}] >>`,
                    `<< /Title (Section ${pad2(pageNum)}) /Parent ${outlines} 0 R${prior}${next} /Dest [${page} 0 R /Fit] >>`,
                    ...rowIds.flatMap((row, rowIdx) => {
                        const rowNum = rowIdx + 1;
                        const yTop = 740 - rowIdx * 62;
                        const value = `seed_${seed}_p${pad2(pageNum)}_r${pad2(rowNum)}`;
                        return [`<< /T (Row${pad2(rowNum)}) /Parent ${group} 0 R /Kids [${row + 1} 0 R] >>`, `<< /Type /Annot /Subtype /Widget /FT /Tx /T (Col01) /Parent ${row} 0 R /P ${page} 0 R /Rect [72 ${yTop - 22} 360 ${yTop}] /V (${value}) /DV (${value}) /DA (/Helv 10 Tf 0 g) >>`];
                    }),
                    ...annotIds.map((_, annotIdx) => {
                        const y = 720 - annotIdx * 110;
                        const code = (Math.imul(seed + pageNum * 31 + annotIdx, 1_664_525) + 1_013_904_223) >>> 0;
                        return `<< /Type /Annot /Subtype /Text /Name /Note /P ${page} 0 R /Rect [400 ${y - 24} 424 ${y}] /Contents (Bench note p${pad2(pageNum)} a${annotIdx + 1} #${code.toString(16)}) /T (BenchAuthor) >>`;
                    }),
                ];
            }),
        ];
        const header = '%PDF-1.7\n%\u00E2\u00E3\u00CF\u00D3\n';
        const [xrefOffset, chunks] = Array.mapAccum(objects, TEXT_ENCODER.encode(header).byteLength, (offset, body, idx) => {
            const chunk = `${idx + 1} 0 obj\n${body}\nendobj\n`;
            return [offset + TEXT_ENCODER.encode(chunk).byteLength, { offset, chunk }] as const;
        });
        const xrefRows = ['0000000000 65535 f ', ...chunks.map(({ offset }) => `${String(offset).padStart(10, '0')} 00000 n `)].join('\n');
        const trailer = `xref\n0 ${objects.length + 1}\n${xrefRows}\ntrailer\n<< /Size ${objects.length + 1} /Root ${catalog} 0 R >>\nstartxref\n${xrefOffset}\n%%EOF\n`;
        const bytes = TEXT_ENCODER.encode([header, ...chunks.map(({ chunk }) => chunk), trailer].join(''));
        const fs = yield* FileSystem.FileSystem;
        const path = yield* FixtureCache.build(kind, { extension: 'pdf', spec: { ...spec, generator: 2 }, build: ({ path: output }) => fs.writeFile(output, bytes) });
        const sha256 = hash('sha256', bytes);
        yield* new Cause.IllegalArgumentError(`Cached form fixture ${kind} differs from its generator`).pipe(Effect.when(fs.readFile(path).pipe(Effect.map((stored) => hash('sha256', stored) !== sha256))));
        return {
            path,
            pages,
            fields: pages * rowsPerPage,
            annotations: pages * annotsPerPage,
            bookmarks: pages,
            sha256,
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { AcrobatFixture };
