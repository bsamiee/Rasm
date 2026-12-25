import { PDF, PdfArray, PdfDict, PdfName, PdfNumber, PdfString } from '@libpdf/core';
import { Array, UndefinedOr } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const samplePdf = async ({ pages, prefix = '', numbered = true, letters = {}, password }: { readonly pages: readonly string[]; readonly prefix?: string; readonly numbered?: boolean; readonly letters?: Readonly<Record<string, string>>; readonly password?: string }) => {
    const document = PDF.create();
    document.getCatalog().set('PageLabels', PdfDict.of({ Nums: PdfArray.of(PdfNumber.of(0), PdfDict.of({ P: PdfString.fromString(prefix), ...(numbered && { S: PdfName.of('D') }) })) }));
    const hex = (code: number, digits: number) => `<${code.toString(16).padStart(digits, '0')}>`;
    const mappings = Array.range(0x20, 0x7e).map((code) => `${hex(code, 2)} ${hex((letters[String.fromCodePoint(code)] ?? '').codePointAt(0) ?? code, 4)}`);
    const unicodeMap = document.createStream({}, new TextEncoder().encode(`begincmap 1 begincodespacerange <00> <ff> endcodespacerange ${mappings.length} beginbfchar ${mappings.join(' ')} endbfchar endcmap`));
    const resolve = (ref: Parameters<PDF['getObject']>[0]) => document.getObject(ref);
    pages.forEach((text) => {
        const page = document.addPage({ width: 300, height: 200 });
        page.drawText(text, { x: 24, y: 150, size: 18 });
        const fonts = page.getResources().getDict('Font', resolve);
        Array.fromIterable(fonts?.keys() ?? []).forEach((name) => {
            fonts?.getDict(name.value, resolve)?.set('ToUnicode', unicodeMap);
        });
    });
    UndefinedOr.map(password, (ownerPassword) => document.setProtection({ userPassword: ownerPassword, ownerPassword }));
    return URL.createObjectURL(new Blob([new Uint8Array(await document.save())], { type: 'application/pdf' }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { samplePdf };
