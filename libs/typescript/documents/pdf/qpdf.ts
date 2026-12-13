import { Array, Effect, Option, Record, Schema } from 'effect';
import { PdfError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILES = { input: 'input.pdf', output: 'output.pdf' } as const;
const EXIT = { Clean: 0, Warnings: 3, Errors: 2 } as const;
const ARGV = {
    Write: (options: readonly string[]) => [FILES.input, ...options, FILES.output],
    Inspect: (options: readonly string[]) => [FILES.input, ...options],
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Dump = Schema.fromJsonString(Schema.Struct({ qpdf: Schema.Tuple([Schema.Unknown, Schema.Record(Schema.String, Schema.Unknown)]) }));
const Linearization = Schema.Struct({ value: Schema.Struct({ '/Linearized': Schema.Finite, '/L': Schema.Int }) });
const ExitStatus = Schema.Struct({ name: Schema.Literal('ExitStatus'), status: Schema.Int });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeExitStatus = Schema.decodeUnknownOption(ExitStatus);
const decodeDump = Schema.decodeEffect(Dump);
const decodeLinearization = Schema.decodeUnknownOption(Linearization);

const run = Effect.fn('Qpdf.run')(function* (job: { readonly mode: keyof typeof ARGV; readonly arguments: readonly string[]; readonly input: Uint8Array }) {
    const argv = ARGV[job.mode](job.arguments);
    const subject = job.arguments.join(' ');
    const lines = { stdout: Array.empty<string>(), stderr: Array.empty<string>() };
    const { default: factory } = yield* Effect.tryPromise({ try: () => import('@neslinesli93/qpdf-wasm'), catch: PdfError.from({ _tag: 'Unavailable' }, '@neslinesli93/qpdf-wasm') });
    const qpdf = yield* Effect.tryPromise({
        try: () =>
            factory({
                print: (line) => {
                    lines.stdout.push(line);
                },
                printErr: (line) => {
                    lines.stderr.push(line);
                },
                quit: (_, exit) => {
                    throw exit;
                },
                thisProgram: 'qpdf',
            }),
        catch: PdfError.from({ _tag: 'Unavailable' }, 'qpdf.wasm'),
    });
    return yield* Effect.try({
        try: () => {
            qpdf.FS.writeFile(FILES.input, job.input);
            const code = qpdf.callMain(argv);
            const output = Array.findFirst(qpdf.FS.readdir('/'), (name) => name === FILES.output).pipe(Option.map((name) => qpdf.FS.readFile(name)));
            return { output, stdout: lines.stdout, stderr: lines.stderr, code };
        },
        catch: (cause) =>
            Option.match(decodeExitStatus(cause), {
                onNone: () => PdfError.of({ _tag: 'Engine', engine: 'qpdf' }, subject, cause),
                onSome: ({ status }) => PdfError.of({ _tag: 'Exit', engine: 'qpdf', code: status }, subject, lines.stderr),
            }),
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Qpdf = {
    run,
    linearize: (bytes: Uint8Array): Effect.Effect<Uint8Array, PdfError> =>
        run({ mode: 'Write', arguments: ['--linearize'], input: bytes }).pipe(Effect.flatMap(({ output, code, stderr }) => Option.filter(output, () => code !== EXIT.Errors).pipe(Effect.fromOption(() => PdfError.of({ _tag: 'Exit', engine: 'qpdf', code }, '--linearize', stderr))))),
    check: Effect.fn('Qpdf.check')(function* (bytes: Uint8Array) {
        const checked = yield* run({ mode: 'Inspect', arguments: ['--check'], input: bytes });
        const dumped = yield* run({ mode: 'Inspect', arguments: ['--json=2', '--json-key=qpdf'], input: bytes });
        const status = yield* Record.findFirst(EXIT, (code) => code === checked.code).pipe(
            Option.map(([decoded]) => decoded),
            Effect.fromOption(() => PdfError.of({ _tag: 'Exit', engine: 'qpdf', code: checked.code }, '--check', checked.stderr)),
        );
        const linearized = yield* dumped.code === EXIT.Errors
            ? Effect.succeed(false)
            : decodeDump(dumped.stdout.join('\n')).pipe(
                  Effect.mapBoth({
                      onFailure: PdfError.from({ _tag: 'Engine', engine: 'qpdf' }, '--json'),
                      onSuccess: ({ qpdf: [, objects] }) => Record.values(objects).some((object) => Option.exists(decodeLinearization(object), ({ value }) => value['/L'] === bytes.length)),
                  }),
              );
        return { status, linearized, messages: [...checked.stdout, ...checked.stderr] };
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Qpdf };
