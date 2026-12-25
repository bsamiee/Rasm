import { Array, Effect, Record, String } from 'effect';
import { PdfError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const FILES = { input: 'input.pdf', output: 'output.pdf' } as const;
const FAILED = { _tag: 'Engine', engine: 'qpdf' } as const satisfies PdfError['reason'];
const LINEARIZED = /<<(?=[^<>]*\/Linearized\s)[^<>]*\/L\s+(?<length>\d+)/v;
const STATUS = { Clean: 0, Warnings: 3, Errors: 2 } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const run = Effect.fn('Qpdf.run')(function* (input: Uint8Array, options: readonly string[]) {
    const engine = yield* Effect.tryPromise({ try: () => import('@mssio/qpdf-wasm').then(({ createQpdf }) => createQpdf({ inline: true })), catch: PdfError.from({ _tag: 'Unavailable' }, '@mssio/qpdf-wasm') });
    return yield* Effect.tryPromise({ try: () => engine.run([FILES.input, ...options], { files: { [FILES.input]: input } }), catch: PdfError.from(FAILED, 'document') });
});

const Qpdf = {
    run,
    rewrite: (input: Uint8Array, options: readonly string[]): Effect.Effect<Uint8Array, PdfError> =>
        run(input, [...options, FILES.output]).pipe(Effect.flatMap(({ exitCode, stderr, files }) => Effect.fromOption(Record.get(files, FILES.output), () => PdfError.of({ ...FAILED, code: exitCode }, 'document rewrite', stderr)))),
    check: Effect.fn('Qpdf.check')(function* (input: Uint8Array) {
        const { exitCode, stdout, stderr } = yield* run(input, ['--check']);
        const [status] = yield* Effect.fromOption(
            Record.findFirst(STATUS, (code) => code === exitCode),
            () => PdfError.of({ ...FAILED, code: exitCode }, 'document check', stderr),
        );
        return { status, linearized: Number(LINEARIZED.exec(new TextDecoder('latin1').decode(input.subarray(0, 1024)))?.groups?.['length']) === input.length, messages: [stdout, stderr].flatMap((text) => Array.fromIterable(String.linesIterator(text))) };
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Qpdf };
