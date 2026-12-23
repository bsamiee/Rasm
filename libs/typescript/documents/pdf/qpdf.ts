import { Array, Effect, flow, Option, Predicate, Record, Schema, String } from 'effect';
import { PdfError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const FILES = { input: 'input.pdf', output: 'output.pdf' } as const;
const STREAMS = { stdout: { descriptor: 1, file: '/stdout' }, stderr: { descriptor: 2, file: '/stderr' } } as const;
const EXIT = { Clean: 0, Warnings: 3, Errors: 2 } as const;
const ARGV = { Write: (options: readonly string[]) => [FILES.input, ...options, FILES.output], Inspect: (options: readonly string[]) => [FILES.input, ...options] } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const callable = <Call extends (...args: never) => unknown>() => Schema.declare((value): value is Call => Predicate.isFunction(value));

const Package = Schema.Struct({ default: callable<() => Promise<unknown>>() });
const Engine = Schema.Struct({
    callMain: callable<(args: readonly string[]) => number>(),
    FS: Schema.Struct({
        streams: Schema.Array(Schema.Unknown),
        close: callable<(stream: unknown) => void>(),
        open: callable<(path: string, flags: string) => unknown>(),
        readdir: callable<(path: string) => readonly string[]>(),
        readFile: callable<(path: string) => Uint8Array>(),
        writeFile: callable<(path: string, data: Uint8Array) => void>(),
    }),
});
const Dump = Schema.fromJsonString(Schema.Struct({ qpdf: Schema.Tuple([Schema.Unknown, Schema.Record(Schema.String, Schema.Unknown)]) }));
const Linearization = Schema.Struct({ value: Schema.Struct({ '/Linearized': Schema.Finite, '/L': Schema.Int }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePackage = Schema.decodeUnknownEffect(Package);
const decodeEngine = Schema.decodeUnknownEffect(Engine);
const decodeDump = Schema.decodeEffect(Dump);
const decodeLinearization = Schema.decodeUnknownOption(Linearization);

const run = Effect.fn('Qpdf.run')(function* (job: { readonly mode: keyof typeof ARGV; readonly arguments: readonly string[]; readonly input: Uint8Array }) {
    const argv = ARGV[job.mode](job.arguments);
    const subject = job.arguments.join(' ');
    const unavailable = PdfError.from({ _tag: 'Unavailable' }, '@neslinesli93/qpdf-wasm');
    const { FS, callMain } = yield* Effect.tryPromise({ try: () => import('@neslinesli93/qpdf-wasm'), catch: unavailable }).pipe(
        Effect.flatMap(flow(decodePackage, Effect.mapError(unavailable))),
        Effect.flatMap(({ default: create }) => Effect.tryPromise({ try: () => create(), catch: unavailable })),
        Effect.flatMap(flow(decodeEngine, Effect.mapError(unavailable))),
    );
    const host: unknown = Reflect.get(globalThis, 'process');
    const held = Predicate.hasProperty(host, 'exitCode') ? Option.some({ host, exitCode: host.exitCode }) : Option.none();
    return yield* Effect.try({
        try: () => {
            Record.values(STREAMS).forEach(({ descriptor, file }) => {
                FS.close(FS.streams[descriptor]);
                FS.open(file, 'w');
            });
            FS.writeFile(FILES.input, job.input);
            const code = callMain(argv);
            const lines = Record.map(STREAMS, ({ file }) => Array.fromIterable(String.linesIterator(new TextDecoder().decode(FS.readFile(file)))));
            const output = Array.findFirst(FS.readdir('/'), (name) => name === FILES.output).pipe(Option.map((name) => FS.readFile(name)));
            return { output, ...lines, code };
        },
        catch: PdfError.from({ _tag: 'Engine', engine: 'qpdf' }, subject),
    }).pipe(Effect.ensuring(Effect.sync(() => Option.map(held, ({ host: process, exitCode }) => Reflect.set(process, 'exitCode', exitCode)))));
});

const Qpdf = {
    run,
    linearize: (bytes: Uint8Array): Effect.Effect<Uint8Array, PdfError> =>
        run({ mode: 'Write', arguments: ['--linearize'], input: bytes }).pipe(Effect.flatMap(({ output, code, stderr }) => Effect.fromOption(code === EXIT.Errors ? Option.none() : output, () => PdfError.of({ _tag: 'Exit', engine: 'qpdf', code }, '--linearize', stderr)))),
    check: Effect.fn('Qpdf.check')(function* (bytes: Uint8Array) {
        const checked = yield* run({ mode: 'Inspect', arguments: ['--check'], input: bytes });
        const dumped = yield* run({ mode: 'Inspect', arguments: ['--json=2', '--json-key=qpdf'], input: bytes });
        const status = yield* Record.findFirst(EXIT, (code) => code === checked.code).pipe(
            Option.map(([decoded]) => decoded),
            Effect.fromOption(() => PdfError.of({ _tag: 'Exit', engine: 'qpdf', code: checked.code }, '--check', checked.stderr)),
        );
        const linearized = yield* dumped.code === EXIT.Errors
            ? Effect.succeed(false)
            : decodeDump(dumped.stdout.join('\n')).pipe(Effect.mapBoth({ onFailure: PdfError.from({ _tag: 'Engine', engine: 'qpdf' }, '--json'), onSuccess: ({ qpdf: [, objects] }) => Record.values(objects).some((object) => Option.exists(decodeLinearization(object), ({ value }) => value['/L'] === bytes.length)) }));
        return { status, linearized, messages: [...checked.stdout, ...checked.stderr] };
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Qpdf };
