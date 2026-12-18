import { assert, describe, it } from '@effect/vitest';
import { Standard } from '@rasm/pdf/conformance/standard';
import { DateTime, Option } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('conformance standards', () => {
    it.for(Standard.literals)('reads %s back from its own claim', (standard) => {
        assert.deepStrictEqual(Standard.of(Standard.claim(standard, DateTime.makeUnsafe('2026-05-01T12:00:00Z'))), Option.some(standard));
    });

    it.for([
        { standard: '2u', designation: 'PDF/A-2u', namespace: 'http://www.aiim.org/pdfa/ns/id/', properties: { part: '2', conformance: 'U' } },
        { standard: '4f', designation: 'PDF/A-4f', namespace: 'http://www.aiim.org/pdfa/ns/id/', properties: { part: '4', conformance: 'F', rev: '2020' } },
        { standard: 'x1a', designation: 'PDF/X-1a:2003', namespace: 'http://www.npes.org/pdfx/ns/id/', properties: { GTS_PDFXVersion: 'PDF/X-1a:2003' } },
        { standard: 'x4', designation: 'PDF/X-4', namespace: 'http://www.npes.org/pdfx/ns/id/', properties: { GTS_PDFXVersion: 'PDF/X-4' } },
        { standard: 'ua1', designation: 'PDF/UA-1', namespace: 'http://www.aiim.org/pdfua/ns/id/', properties: { part: '1' } },
        { standard: 'ua2', designation: 'PDF/UA-2', namespace: 'http://www.aiim.org/pdfua/ns/id/', properties: { part: '2', rev: '2024' } },
    ] as const)('identifies $designation by the XMP properties of its standard', ({ standard, designation, namespace, properties }) => {
        const claim = Standard.claim(standard, DateTime.makeUnsafe('2026-05-01T12:00:00Z'));
        assert.deepStrictEqual([Standard.designation(standard), claim.namespace, claim.properties], [designation, namespace, properties]);
    });

    it('claims PDF/VT with a whole second modification date', () => {
        assert.strictEqual(Standard.claim('vt1', DateTime.makeUnsafe('2026-05-01T12:00:00.750Z')).properties['GTS_PDFVTModDate'], '2026-05-01T12:00:00Z');
    });

    it.for([
        { name: 'an unknown namespace', namespace: 'http://example.org/unknown/', properties: { part: '1' } },
        { name: 'a PDF/A part without its conformance level', namespace: 'http://www.aiim.org/pdfa/ns/id/', properties: { part: '2' } },
    ])('finds no standard in $name', ({ namespace, properties }) => {
        assert.isTrue(Option.isNone(Standard.of({ namespace, properties })));
    });

    it.for([
        { claims: ['2b', 'ua1', 'ua2'], prefixes: ['pdfuaid'] },
        { claims: ['3a', 'ua1', 'x4'], prefixes: ['pdfuaid', 'pdfxid'] },
        { claims: ['4', 'ua2'], prefixes: [] },
        { claims: ['2b'], prefixes: [] },
        { claims: ['ua1', 'x4'], prefixes: [] },
    ] as const)('declares extension schemas $prefixes beside $claims', ({ claims, prefixes }) => {
        assert.deepStrictEqual<readonly string[]>(
            Standard.extensions(claims).map(({ prefix }) => prefix),
            prefixes,
        );
    });
});
