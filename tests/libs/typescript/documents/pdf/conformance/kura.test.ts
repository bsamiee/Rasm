import { layer as nodeServicesLayer } from '@effect/platform-node/NodeServices';
import { assert, describe, it, layer } from '@effect/vitest';
import { type PDFPage, rgb } from '@libpdf/core';
import { Finding } from '@rasm/pdf/conformance/finding';
import { Kura } from '@rasm/pdf/conformance/kura';
import { KuraNative } from '@rasm/pdf/conformance/kura-native.node';
import { Preflight } from '@rasm/pdf/conformance/preflight';
import { Encryption } from '@rasm/pdf/protection/encryption';
import { Effect, Layer, Option } from 'effect';
import { qpdf } from '#/qpdf';
import { samplePdf } from '#/sample-pdf';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe.each([
    { engine: 'wasm', kura: Layer.effect(Kura, Kura.make()) },
    { engine: 'native', kura: Layer.effect(Kura, KuraNative.make).pipe(Layer.provide(nodeServicesLayer)) },
])('Kura on its $engine engine', ({ kura: engine }) => {
    layer(engine)((suite) => {
        suite.effect(
            'converts a page into a compliant archive',
            Effect.fnUntraced(function* () {
                const kura = yield* Kura;
                const plain = yield* samplePdf({ lines: ['Archive body'] });
                const { pdf } = yield* kura.convert(plain, Option.some('2b'));
                yield* qpdf(pdf);
                const [before, after] = yield* Effect.forEach([plain, pdf], (bytes) => kura.check(bytes, Option.some('2b')));
                assert.deepStrictEqual([before?.compliant, after?.compliant], [false, true]);
            }),
        );

        suite.effect(
            'converts colors of the chosen objects alone',
            Effect.fnUntraced(function* () {
                const kura = yield* Kura;
                const bytes = yield* samplePdf({ draw: (page) => page.drawRectangle({ x: 0, y: 0, width: 50, height: 50, color: rgb(1, 0, 0) }) });
                const converted = yield* Effect.forEach([['text', 'vector'], ['images']] as const, (convertObjects) => kura.convert(bytes, Option.some('2b'), { convertColors: 'gray', convertObjects: [...convertObjects] }).pipe(Effect.map(({ findings }) => findings.some(({ code }) => code === 'COLOR_CONVERTED'))));
                assert.deepStrictEqual(converted, [true, false]);
            }),
        );

        suite.effect(
            'names why it refuses a file',
            Effect.fnUntraced(function* () {
                const kura = yield* Kura;
                const locked = yield* Encryption.protect(yield* samplePdf({}), { userPassword: 'user', ownerPassword: 'owner' });
                const checks = yield* Effect.forEach(
                    [
                        { bytes: locked, options: { password: 'user' } },
                        { bytes: locked, options: { password: 'wrong' } },
                        { bytes: locked, options: {} },
                        { bytes: new TextEncoder().encode('%PDF-bad'), options: {} },
                    ],
                    ({ bytes, options }) => kura.check(bytes, Option.some('2b'), options).pipe(Effect.match({ onFailure: ({ reason }) => reason, onSuccess: ({ compliant }) => compliant })),
                );
                const { reason } = yield* kura.convert(yield* samplePdf({}), Option.some('x4p')).pipe(Effect.flip);
                assert.deepStrictEqual(checks, [false, { _tag: 'PasswordRejected' }, { _tag: 'PasswordRequired' }, { _tag: 'Malformed' }]);
                assert.deepStrictEqual(reason, { _tag: 'Nonconforming', engine: 'kura', suggested: 'x4' });
            }),
        );

        suite.effect(
            'reports the pages a preflight profile hits, with its variables and beside document findings',
            Effect.fnUntraced(function* () {
                const bytes = yield* samplePdf(...[4, 12, 8].map((size) => ({ draw: (page: PDFPage) => page.drawText('Text', { x: 72, y: 72, size }) })));
                const profile = Preflight.Profile.make({
                    'kura-profile': 1,
                    variables: [{ name: 'least', type: 'text', default: '5pt' }],
                    checks: [
                        { name: 'Small text', severity: 'Error', all: [{ check: 'text.size', op: '<', value: '{least}' }] },
                        { name: 'Few pages', severity: 'Warn', all: [{ check: 'document.page_count', op: '<', value: 9 }] },
                    ],
                });
                const small = (detail: string, ...pages: readonly number[]) => Finding.make({ code: 'CHECK_HIT', detail, severity: 'Error', pages, fixed: false, clause: Option.none(), source: 'kura' });
                const few = Finding.make({ code: 'CHECK_HIT', detail: 'Warning: Few pages (1 hit(s))', severity: 'Warn', pages: [], fixed: false, clause: Option.none(), source: 'kura' });
                const reports = yield* Effect.forEach([{}, { pages: [1] }, { pages: [2], variables: { least: '10pt' } }], (options) => Preflight.run(bytes, profile, options));
                assert.deepStrictEqual(
                    reports.map(({ findings }) => findings.filter(({ code }) => code === 'CHECK_HIT')),
                    [[small('Error: Small text (1 hit(s), page 1)', 0), few], [few], [small('Error: Small text (2 hit(s), pages 1, 3)', 0, 2), few]],
                );
                assert.deepStrictEqual(
                    reports.map((report) => report.passed()),
                    [false, true, false],
                );
                assert.deepStrictEqual(reports[1]?.summary(), { Info: 0, Warn: 1, Error: 0 });
            }),
        );
    });
});

describe('Kura rejections', () => {
    it.effect.each([
        { name: 'a level the file could meet', rejection: { errorCode: 'TRANSPARENCY_P1', suggestedLevel: '2b' }, expected: { _tag: 'Nonconforming', engine: 'kura', suggested: '2b' } },
        { name: 'no level outside the standards', rejection: { errorCode: 'TRANSPARENCY_P1', suggestedLevel: 'none' }, expected: { _tag: 'Nonconforming', engine: 'kura' } },
        { name: 'an engine fault for a code it does not know', rejection: { errorCode: 'UNLISTED' }, expected: { _tag: 'Engine', engine: 'kura' } },
    ])(
        'reports $name',
        Effect.fnUntraced(function* ({ rejection, expected }) {
            const kura = yield* Kura.make(() => Effect.succeed({ ok: false, error: 'rejected', ...rejection }));
            const { reason } = yield* kura.check(new Uint8Array(), Option.some('1b')).pipe(Effect.flip);
            assert.deepStrictEqual<unknown>(reason, expected);
        }),
    );

    it.effect(
        'keeps the exit code of a native run that ends without a report',
        Effect.fnUntraced(function* () {
            const native = yield* KuraNative.make;
            const { reason } = yield* native.convert(yield* samplePdf({}), Option.some('2b'), { inkLimit: 99 }).pipe(Effect.flip);
            assert.deepStrictEqual(reason, { _tag: 'Exit', engine: 'kura', code: 64 });
        }, Effect.provide(nodeServicesLayer)),
    );
});
