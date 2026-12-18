import { assert, layer } from '@effect/vitest';
import { PDF, PdfArray, PdfStream } from '@libpdf/core';
import { Kura } from '@rasm/pdf/conformance/kura';
import { Validation } from '@rasm/pdf/conformance/validation';
import { PdfError } from '@rasm/pdf/errors';
import { Array, Effect, Layer, Option, Order } from 'effect';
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

    it.effect.each([
        { name: 'counting the carriage return that ends its data', declared: 4, expected: { compliant: true, findings: [] } },
        { name: 'two bytes short of its data', declared: 2, expected: { compliant: false, findings: ['kura FILE_STRUCTURE_NONCONFORMING', 'page-validation ISO 19005-2:2011:6.1.7.1:1'] } },
    ])(
        'judges a stream Length $name',
        Effect.fnUntraced(function* ({ declared, expected }) {
            const kura = yield* Kura;
            const { pdf } = yield* kura.convert(yield* samplePdf({ lines: ['Validation body'] }), Option.some('2b'));
            const document = yield* Effect.promise(() => PDF.load(pdf));
            const page = yield* Effect.fromNullishOr(document.getPage(0));
            const data = 'q Q\r';
            page.dict.set('Contents', PdfArray.of(...Array.fromNullishOr(page.dict.get('Contents')), document.context.register(new PdfStream([], new TextEncoder().encode(data)))));
            const saved = yield* Effect.promise(() => document.save({ incremental: true, compressStreams: false }));
            const bytes = saved.with(new TextDecoder('latin1').decode(saved).indexOf(`>>\nstream\n${data}\nendstream`) - 1, String(declared).charCodeAt(0));
            const { compliant, findings } = yield* Validation.validate(bytes, '2b');
            assert.deepStrictEqual(
                {
                    compliant,
                    findings: Array.sort(
                        findings.map(({ source, code }) => `${source} ${code}`),
                        Order.String,
                    ),
                },
                expected,
            );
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
