import { Array, Effect, Formatter, Record, Schema, String } from 'effect';
import { PdfError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const FAILED = { _tag: 'Failed', engine: 'qpdf' } as const satisfies PdfError['reason'];
const INPUT = 'input.pdf';

// --- [TYPES] ---------------------------------------------------------------------------

const Status = Schema.Literals([0, 3, 2]).transform(['Clean', 'Warnings', 'Errors']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeStatus = Schema.decodeUnknownEffect(Status);

const execute = Effect.fnUntraced(function* (options: readonly string[], files: Readonly<Record<string, Uint8Array>>) {
    const engine = yield* Effect.tryPromise({ try: () => import('@mssio/qpdf-wasm').then(({ createQpdf }) => createQpdf({ inline: true })), catch: PdfError.from({ _tag: 'Unavailable' }, '@mssio/qpdf-wasm') });
    return yield* Effect.tryPromise({ try: () => engine.run([...options], { files }), catch: PdfError.from(FAILED, 'document') });
});

const run = Effect.fn('Qpdf.run')((input: Uint8Array, options: readonly string[]) => execute([INPUT, ...options], { [INPUT]: input }));

const Qpdf = {
    run,
    rewrite: Effect.fn('Qpdf.rewrite')(function* (input: Uint8Array, job: Record.ReadonlyRecord<string, unknown>) {
        const outputFile = 'output.pdf';
        const { exitCode, stderr, files } = yield* execute(['--job-json-file=job.json'], { [INPUT]: input, 'job.json': new TextEncoder().encode(Formatter.formatJson({ ...job, inputFile: INPUT, outputFile })) });
        return yield* Effect.fromOption(Record.get(files, outputFile), () => PdfError.of({ ...FAILED, code: exitCode }, 'document rewrite', stderr));
    }),
    check: Effect.fn('Qpdf.check')(function* (input: Uint8Array, password = '') {
        const { exitCode, stdout, stderr } = yield* run(input, [`--password=${password}`, '--check']);
        const status = yield* Effect.mapError(decodeStatus(exitCode), () => PdfError.of({ ...FAILED, code: exitCode }, 'document check', stderr));
        const messages = [stdout, stderr].flatMap((text) => Array.fromIterable(String.linesIterator(text)));
        return { status, linearized: messages.includes('File is linearized'), messages };
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Qpdf };
