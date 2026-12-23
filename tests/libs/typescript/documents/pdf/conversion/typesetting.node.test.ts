import { assert, describe, it } from '@effect/vitest';
import { Kura } from '@rasm/pdf/conformance/kura';
import { Validation } from '@rasm/pdf/conformance/validation';
import { Text } from '@rasm/pdf/content/text';
import { Typesetting } from '@rasm/pdf/conversion/typesetting.node';
import { Document } from '@rasm/pdf/document';
import { Metadata } from '@rasm/pdf/interchange/metadata';
import { DateTime, Effect } from 'effect';
import { TestClock } from 'effect/testing';
import { qpdf } from '#/qpdf';

// --- [TESTS] ---------------------------------------------------------------------------

describe('typesetting', () => {
    it.effect(
        'compiles markup with its inputs and files at the current time',
        Effect.fnUntraced(function* () {
            const now = DateTime.makeUnsafe('2026-03-15T08:30:00Z');
            yield* now.pipe(DateTime.toEpochMillis, TestClock.setTime);
            const document = yield* Document.open(yield* Typesetting.pdf({ main: '#set document(title: sys.inputs.title)\n#read("note.txt")', inputs: { title: 'Report' }, files: { 'note.txt': new TextEncoder().encode('Shadow body') } }));
            const { info } = yield* Metadata.read(document);
            const layout = yield* Text.extract({ document, index: 0 });
            assert.deepStrictEqual([info.Title, info.CreationDate, layout.text().trim()], ['Report', now, 'Shadow body']);
        }),
    );

    it.effect.each(['2b', 'ua1'] as const)(
        'meets the standard asked for (%s)',
        Effect.fnUntraced(
            function* (standard) {
                const { findings } = yield* Validation.validate(yield* Typesetting.pdf({ main: '#set document(title: "Report")\n= Heading\nBody' }, { standard, tagged: true }), standard);
                assert.deepStrictEqual(findings, []);
            },
            Effect.provideServiceEffect(Kura, Kura.make()),
        ),
    );

    it.effect(
        'writes structure tags unless told not to',
        Effect.fnUntraced(function* () {
            const roots = yield* Effect.forEach([{}, { tagged: false }] as const, (options) =>
                Typesetting.pdf({ main: '= Heading' }, options).pipe(
                    Effect.flatMap((bytes) => qpdf(bytes)),
                    Effect.map((read) => read('trailer', '/Root', '/StructTreeRoot', '/Type')),
                ),
            );
            assert.deepStrictEqual(roots, ['/StructTreeRoot', undefined]);
        }),
    );

    it.effect.each([
        { name: 'broken markup', main: '#unclosed(', options: {}, expected: { _tag: 'Malformed' } },
        { name: 'a standard typst cannot write', main: 'Body', options: { standard: 'x1a' }, expected: { _tag: 'Unsupported', engine: 'typst' } },
        { name: 'an accessible document without a title', main: 'Body', options: { standard: 'ua1' }, expected: { _tag: 'Nonconforming', engine: 'typst' } },
    ] as const)(
        'refuses $name',
        Effect.fnUntraced(function* ({ main, options, expected }) {
            const { reason } = yield* Typesetting.pdf({ main }, options).pipe(Effect.flip);
            assert.deepStrictEqual(reason, expected);
        }),
    );
});
