import { PDF } from '@libpdf/core';
import { Array } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const hex = (text: string) =>
    Array.fromIterable(text)
        .map((letter) => (letter.codePointAt(0) ?? 0).toString(16).padStart(4, '0'))
        .join('');

const stream = (content: string) => `<</Length ${content.length}>>stream\n${content}\nendstream`;

const write = ({ pages, prefix = '', letters = {} }: { readonly pages: readonly string[]; readonly prefix?: string; readonly letters?: Readonly<Record<string, string>> }) => {
    const mapped = Object.entries(letters).map(([code, letter]) => `<${(code.codePointAt(0) ?? 0).toString(16)}> <${hex(letter)}>`);
    const objects = [
        `<</Type/Catalog/Pages 2 0 R/PageLabels<</Nums[0<</S/D/P(${prefix})>>]>>>>`,
        `<</Type/Pages/Count ${pages.length}/Kids[${pages.map((_, index) => `${5 + 2 * index} 0 R`).join(' ')}]>>`,
        `<</Type/Font/Subtype/Type1/BaseFont/Helvetica/Encoding/WinAnsiEncoding${mapped.length === 0 ? '' : '/ToUnicode 4 0 R'}>>`,
        stream(`/CIDInit /ProcSet findresource begin 12 dict begin begincmap /CMapName /Sample def /CMapType 2 def 1 begincodespacerange <00> <ff> endcodespacerange ${mapped.length} beginbfchar ${mapped.join(' ')} endbfchar endcmap end end`),
        ...pages.flatMap((text, index) => [`<</Type/Page/Parent 2 0 R/MediaBox[0 0 300 200]/Resources<</Font<</F 3 0 R>>>>/Contents ${6 + 2 * index} 0 R>>`, stream(`BT /F 18 Tf 24 150 Td (${text}) Tj ET`)]),
    ].map((body, index) => `${index + 1} 0 obj\n${body}\nendobj\n`);
    const start = '%PDF-1.7\n';
    const offsets = Array.scan(objects, start.length, (at, object) => at + object.length);
    const size = objects.length + 1;
    const table = offsets.slice(0, -1).map((at) => `${`${at}`.padStart(10, '0')} 00000 n \n`);
    return new TextEncoder().encode(`${start}${objects.join('')}xref\n0 ${size}\n0000000000 65535 f \n${table.join('')}trailer\n<</Size ${size}/Root 1 0 R>>\nstartxref\n${offsets.at(-1)}\n%%EOF`);
};

const samplePdf = (content: Parameters<typeof write>[0]) => URL.createObjectURL(new Blob([write(content)], { type: 'application/pdf' }));

const lockedPdf = async (password: string, content: Parameters<typeof write>[0]) => {
    const document = await PDF.load(write(content));
    document.setProtection({ userPassword: password, ownerPassword: password });
    return URL.createObjectURL(new Blob([new Uint8Array(await document.save())], { type: 'application/pdf' }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { lockedPdf, samplePdf };
