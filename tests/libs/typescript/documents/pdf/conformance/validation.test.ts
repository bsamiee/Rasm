import { assert, layer } from '@effect/vitest';
import { Kura } from '@rasm/pdf/conformance/kura';
import { Validation } from '@rasm/pdf/conformance/validation';
import { PdfError } from '@rasm/pdf/errors';
import { Effect, Layer, Option } from 'effect';
import { samplePdf } from '#/sample-pdf';

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Layer.effect(Kura, Kura.make()))('Validation', (it) => {
    it.effect(
        'passes a file once both engines find it compliant',
        Effect.fnUntraced(function* () {
            const kura = yield* Kura;
            const plain = yield* samplePdf({ lines: ['Validation body'] });
            const { pdf } = yield* kura.convert(plain, Option.some('2b'));
            const [before, after] = yield* Effect.forEach([plain, pdf], (bytes) => Validation.validate(bytes, '2b'));
            assert.deepStrictEqual([before?.compliant, after?.compliant], [false, true]);
            assert.sameMembers([...new Set(before?.findings.map(({ source }) => source))], ['kura', 'page-validation']);
        }),
    );

    it.effect(
        'names the clause and pages of a broken rule',
        Effect.fnUntraced(function* () {
            const { findings } = yield* Validation.validate(yield* samplePdf({ lines: ['Validation body'] }), '2b');
            const embedding = findings.filter(({ clause }) => Option.contains(clause, '6.2.11.4.1'));
            assert.isNotEmpty(embedding);
            assert.isTrue(embedding.every(({ severity, source }) => severity === 'Error' && source === 'page-validation'));
        }),
    );

    it.effect(
        'reports page validation alone for a profile kura does not support',
        Effect.fnUntraced(function* () {
            const { compliant, findings } = yield* Validation.validate(yield* samplePdf({}), 'ua1');
            assert.isFalse(compliant);
            assert.deepStrictEqual([...new Set(findings.map(({ source }) => source))], ['page-validation']);
        }),
    );

    it.effect(
        'calls bytes that hold no document malformed',
        Effect.fnUntraced(function* () {
            const error = yield* Validation.validate(new TextEncoder().encode('%PDF-bad'), '2b').pipe(Effect.flip);
            assert.instanceOf(error, PdfError);
            assert.deepStrictEqual(error.reason, { _tag: 'Malformed' });
        }),
    );
});
