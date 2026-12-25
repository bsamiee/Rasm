import type { MainModule } from '@u1f992/gs-wasm';
import { Bytes, Effect, Match, MutableRef, Option, Predicate, Record, Result, Schema } from 'effect';
import { PdfError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const FAILED = { _tag: 'Failed', engine: 'ghostscript' } as const satisfies PdfError['reason'];
const ROOT = { input: '/input', output: '/output' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Parameter = number | boolean | string | { readonly name: string } | { readonly file: Uint8Array };

const Entry = Schema.Struct({ mode: Schema.Int });
const Files = Schema.Record(Schema.String, Schema.Uint8Array);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeListing = Schema.decodeUnknownEffect(Schema.Array(Schema.String));
const decodeEntry = Schema.decodeUnknownEffect(Entry);
const decodeFiles = Schema.decodeEffect(Files);

const Ghostscript = {
    run: Effect.fn('Ghostscript.run')(function* ({
        device,
        input,
        output,
        parameters = {},
    }: {
        readonly device: 'tiffsep' | 'tiffsep1' | 'psdcmyk' | 'psdcmyk16' | 'pdfwrite' | 'ps2write' | 'eps2write' | 'bbox';
        readonly input: Uint8Array;
        readonly output: string;
        readonly parameters?: Readonly<Record<string, Parameter>>;
    }) {
        const subject = `ghostscript ${device}`;
        const chunks: Record<'stdout' | 'stderr', Uint8Array<ArrayBuffer>[]> = { stdout: [], stderr: [] };
        const module = MutableRef.make(Option.none<MainModule>());
        const { main } = yield* Effect.tryPromise({ try: () => import('@u1f992/gs-wasm'), catch: PdfError.from({ _tag: 'Unavailable' }, '@u1f992/gs-wasm') });
        const parameterFiles = Record.filterMap(parameters, (value) => (Predicate.hasProperty(value, 'file') ? Result.succeed(value.file) : Result.failVoid));
        const printed = () => Record.map(chunks, (parts) => new TextDecoder().decode(Bytes.concat(parts)));
        const switches = Record.collect(parameters, (key, value: Parameter) =>
            Match.value(value).pipe(
                Match.withReturnType<readonly string[]>(),
                Match.when(Predicate.isString, (text) => [`-s${key}=${text}`]),
                Match.when(Predicate.isNumber, (number) => [`-d${key}=${number}`]),
                Match.when(Predicate.isBoolean, (flag) => [`-d${key}=${flag}`]),
                Match.when(Predicate.hasProperty('name'), ({ name }) => [`-d${key}=/${name}`]),
                Match.when(Predicate.hasProperty('file'), () => [`--permit-file-read=/${key}`, `-s${key}=/${key}`]),
                Match.exhaustive,
            ),
        ).flat();
        const code = yield* Effect.tryPromise({
            try: () =>
                main(['-q', '-dBATCH', '-dNOPAUSE', `-sDEVICE=${device}`, ...switches, `-sOutputFile=${ROOT.output}/${output}`, ROOT.input], (instance, gs) => {
                    MutableRef.set(module, Option.some(gs));
                    gs.FS.mkdirTree(ROOT.output);
                    gs.FS.writeFile(ROOT.input, input);
                    Record.toEntries(parameterFiles).forEach(([key, bytes]) => {
                        gs.FS.writeFile(`/${key}`, bytes);
                    });
                    const collect = (stream: keyof typeof chunks) => (chunk: Uint8Array) => {
                        chunks[stream].push(chunk.slice());
                        return chunk.length;
                    };
                    instance.setStdio(null, collect('stdout'), collect('stderr'));
                }),
            catch: (cause) => PdfError.of(FAILED, subject, new Error(Record.values(printed()).join('\n'), { cause })),
        });
        const { stdout, stderr } = printed();
        yield* code === 0 ? Effect.void : PdfError.of({ ...FAILED, code }, subject, stderr);
        const gs = yield* Effect.fromOption(MutableRef.get(module), () => PdfError.of(FAILED, subject));
        const fileNames = yield* decodeListing(gs.FS.readdir(ROOT.output)).pipe(
            Effect.flatMap((names) => Effect.filter(names, (name) => Effect.map(decodeEntry(gs.FS.stat(`${ROOT.output}/${name}`)), ({ mode }) => gs.FS.isFile(mode)))),
            Effect.orDie,
        );
        const files = yield* decodeFiles(Record.fromIterableWith(fileNames, (name) => [name, gs.FS.readFile(`${ROOT.output}/${name}`)])).pipe(Effect.orDie);
        return { files, stdout, stderr };
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ghostscript };
