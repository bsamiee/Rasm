import { Array, Effect, FileSystem, Layer, Match, Option, Path, Predicate, Record, Schema, Stream, String } from 'effect';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import { binaryPath } from 'kura-pdf';
import { ConformanceEngine } from '#/conformance/engine';
import { PdfError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const FAILED = { _tag: 'Failed', engine: ConformanceEngine.engine } as const satisfies PdfError['reason'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeLine = Schema.decodeOption(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const NodeConformanceEngine = Layer.effect(
    ConformanceEngine,
    Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const path = yield* Path.Path;
        const spawner = yield* ChildProcessSpawner.ChildProcessSpawner;
        const program = yield* Effect.fromOption(Option.fromNullOr(binaryPath()), () => PdfError.of({ _tag: 'Unavailable' }, 'kura binary'));
        return Effect.fnUntraced(function* (input, { level, options: { native = {}, ...options }, check, profile, variables = {} }) {
            const stagingFailure = PdfError.from(FAILED, program);
            const folder = yield* fs.makeTempDirectoryScoped().pipe(Effect.mapError(stagingFailure));
            const writeInput = (name: string, bytes: Uint8Array) => fs.writeFile(path.join(folder, name), bytes).pipe(Effect.as(path.join(folder, name)), Effect.mapError(stagingFailure));
            const settings: Record.ReadonlyRecord<string, unknown> = { ...options, ...native, check, ...(profile !== undefined && { profile: new TextEncoder().encode(profile) }) };
            const switches = yield* Effect.forEach(Record.toEntries(settings), ([key, value]) => {
                const flag = `--${String.kebabCase(key)}`;
                return Match.value(value).pipe(
                    Match.withReturnType<Effect.Effect<readonly string[], PdfError>>(),
                    Match.when(true, () => Effect.succeed([flag])),
                    Match.when(Predicate.isUint8Array, (bytes) => Effect.map(writeInput(key, bytes), (file) => [flag, file])),
                    Match.when(Predicate.or(Predicate.isString, Predicate.isNumber), (scalar) => Effect.succeed([flag, `${scalar}`])),
                    Match.when(Predicate.isTupleOfAtLeast(1), (items) => Effect.succeed([flag, items.filter(Predicate.isString).join(',')])),
                    Match.orElse(() => Effect.succeed([])),
                );
            });
            const output = path.join(folder, 'output.pdf');
            const args = [...Option.match(level, { onNone: () => [], onSome: (target) => ['--level', target] }), ...switches.flat(), ...Record.collect(variables, (name, value) => ['--var', `${name}=${value}`]).flat(), yield* writeInput('input.pdf', input), ...(check ? [] : [output])];
            const subject = CommandLine.display([program, ...args]);
            const runFailure = Effect.mapError(PdfError.from(FAILED, subject));
            const handle = yield* runFailure(spawner.spawn(ChildProcess.make(program, args, { cwd: folder, stdin: 'ignore' })));
            const [stdout, stderr, code] = yield* runFailure(Effect.all([handle.stdout.pipe(Stream.decodeText, Stream.mkString), handle.stderr.pipe(Stream.decodeText, Stream.mkString), handle.exitCode], { concurrency: 'unbounded' }));
            const report = yield* Effect.fromOption(
                Array.findFirst(String.split(stdout, '\n'), (line) => decodeLine(line)),
                () => PdfError.of({ ...FAILED, code }, subject, stderr),
            );
            const pdf = yield* runFailure(Effect.when(fs.readFile(output), fs.exists(output)));
            return { ...report, ...Record.getSomes({ pdf }) };
        });
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeConformanceEngine };
