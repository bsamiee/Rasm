import { assert, describe, it } from '@effect/vitest';
import { Standard } from '@rasm/pdf/conformance/standard';
import { Array, DateTime, Option } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe('conformance standards', () => {
    it.for([
        { standard: '2u', designation: 'PDF/A-2u', properties: { part: '2', conformance: 'U' } },
        { standard: '4f', designation: 'PDF/A-4f', properties: { part: '4', conformance: 'F', rev: '2020' } },
        { standard: 'x1a', designation: 'PDF/X-1a:2003', properties: { GTS_PDFXVersion: 'PDF/X-1a:2003' } },
        { standard: 'x4', designation: 'PDF/X-4', properties: { GTS_PDFXVersion: 'PDF/X-4' } },
        { standard: 'ua2', designation: 'PDF/UA-2', properties: { part: '2', rev: '2024' } },
    ] as const)('identifies $designation by the XMP properties of its standard', ({ standard, designation, properties }) => {
        const claim = Standard.claim(standard, DateTime.makeUnsafe('2026-05-01T12:00:00Z'));
        assert.deepStrictEqual([Standard.of({ namespace: claim.namespace, properties }), Standard.designation(standard), claim.properties], [Option.some(standard), designation, properties]);
    });

    it('tells every standard apart by its claim alone', () => {
        const read = Standard.literals.map((standard) => Standard.of(Standard.claim(standard, DateTime.makeUnsafe('2026-05-01T12:00:00Z'))));
        assert.deepStrictEqual<readonly string[]>(Array.getSomes(read), Standard.literals);
    });

    it.for([
        { name: 'an unknown namespace', namespace: 'http://example.org/unknown/', properties: { part: '1' } },
        { name: 'a PDF/A part without its conformance level', namespace: 'http://www.aiim.org/pdfa/ns/id/', properties: { part: '2' } },
    ])('finds no standard in $name', ({ namespace, properties }) => {
        assert.isTrue(Option.isNone(Standard.of({ namespace, properties })));
    });

    it.for([
        { claims: ['3a', 'ua1', 'ua2', 'x4'], prefixes: ['pdfuaid', 'pdfxid'] },
        { claims: ['4', 'ua2'], prefixes: [] },
    ] as const)('declares extension schemas $prefixes beside $claims', ({ claims, prefixes }) => {
        assert.deepStrictEqual<readonly string[]>(
            Standard.extensionSchemas(claims).map(({ prefix }) => prefix),
            prefixes,
        );
    });
});
