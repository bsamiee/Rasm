import { assert, describe, it } from '@effect/vitest';
import { ConformanceReport } from '@rasm/pdf/conformance/report';
import { typeset } from '@rasm/pdf/conversion/typeset.node';
import { Metadata } from '@rasm/pdf/interchange/metadata';
import { DateTime, Effect, Logger, Queue } from 'effect';
import { TestClock } from 'effect/testing';
import { pageTexts } from '#/page-texts';
import { readWithQpdf } from '#/read-with-qpdf';

// --- [TESTS] ---------------------------------------------------------------------------

describe('typesetting', () => {
    it.effect(
        'compiles markup with its inputs and files at the current time',
        Effect.fnUntraced(function* () {
            const now = DateTime.makeUnsafe('2026-03-15T08:30:00Z');
            yield* now.pipe(DateTime.toEpochMillis, TestClock.setTime);
            const document = yield* typeset({ main: '#set document(title: sys.inputs.title)\n#read("note.txt")', inputs: { title: 'Report' }, files: { 'note.txt': new TextEncoder().encode('skipped Shadow body').subarray(8) } });
            const { info } = yield* Metadata.read(document);
            assert.deepStrictEqual([info.Title, info.CreationDate, yield* pageTexts(document)], ['Report', now, ['Shadow body']]);
        }),
    );

    it.effect(
        'meets the standard asked for',
        Effect.fnUntraced(function* () {
            const document = yield* typeset({ main: '#set document(title: "Report")\n= Heading\nBody' }, { standard: '2b' });
            const { findings } = yield* ConformanceReport.validate(document, '2b');
            assert.deepStrictEqual(findings, []);
        }),
    );

    it.effect(
        'warns of a font the source names and nothing supplies',
        Effect.fnUntraced(function* () {
            const logs = yield* Queue.unbounded<string>();
            const logger = Logger.layer([Logger.make(({ logLevel }) => Queue.offerUnsafe(logs, logLevel))]);
            const warnings = yield* Effect.forEach(['Body', '#set text(font: "Absent")\nBody'], (main) => Effect.andThen(Effect.provide(typeset({ main }), logger), Queue.clear(logs)));
            assert.deepStrictEqual(warnings, [[], ['Warn']]);
        }),
    );

    it.effect(
        'writes structure tags unless told not to',
        Effect.fnUntraced(function* () {
            const roots = yield* Effect.forEach([{}, { tagged: false }] as const, (options) =>
                typeset({ main: '= Heading' }, options).pipe(
                    Effect.flatMap((document) => document.bytes),
                    Effect.flatMap((bytes) => readWithQpdf(bytes)),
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
            const { reason } = yield* typeset({ main }, options).pipe(Effect.flip);
            assert.deepStrictEqual(reason, expected);
        }),
    );
});
