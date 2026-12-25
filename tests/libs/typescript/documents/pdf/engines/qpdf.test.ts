import { assert, describe, it } from '@effect/vitest';
import { PdfDocument } from '@rasm/pdf/document';
import { Qpdf } from '@rasm/pdf/engines/qpdf';
import { Effect } from 'effect';
import { samplePdf } from '#/sample-pdf';

// --- [TESTS] ---------------------------------------------------------------------------

describe('structural check', () => {
    it.effect(
        'tells a clean file from a damaged one and from no file at all',
        Effect.fnUntraced(function* () {
            const bytes = yield* (yield* samplePdf({})).save();
            const checks = yield* Effect.forEach([bytes, bytes.subarray(0, -40), new TextEncoder().encode('no document')], (input) => Qpdf.check(input));
            assert.deepStrictEqual(
                checks.map(({ status }) => status),
                ['Clean', 'Warnings', 'Errors'],
            );
        }),
    );

    it.effect(
        'calls a file linearized until an update is appended to it',
        Effect.fnUntraced(function* () {
            const plain = yield* (yield* samplePdf({})).save();
            const linearized = yield* (yield* samplePdf({})).save({ linearize: true });
            const document = yield* PdfDocument.open(linearized);
            yield* Effect.flatMap(document.page(0), (page) => page.rotate(90));
            const locked = yield* document.save({ linearize: true, protection: { ownerPassword: 'owner', userPassword: 'user' } });
            const checks = yield* Effect.forEach([[plain], [linearized], [yield* document.bytes], [locked, 'user']] as const, ([input, password]) => Qpdf.check(input, password));
            assert.deepStrictEqual(
                checks.map(({ status, linearized: isLinearized }) => [status, isLinearized]),
                [
                    ['Clean', false],
                    ['Clean', true],
                    ['Clean', false],
                    ['Clean', true],
                ],
            );
        }),
    );
});
