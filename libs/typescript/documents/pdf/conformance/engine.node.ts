import { runProcess } from '@rasm/process/run';
import { Array, Effect, FileSystem, Function, Layer, Match, Option, Path, Predicate, Record, Redacted, Schema, String } from 'effect';
import { ChildProcessSpawner, CommandLine } from 'effect/process';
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
        const provide = Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, yield* ChildProcessSpawner.ChildProcessSpawner);
        const program = yield* Effect.fromOption(Option.fromNullOr(binaryPath()), () => PdfError.of({ _tag: 'Unavailable' }, 'kura binary'));
        const stagingFailure = Effect.mapError(PdfError.from(FAILED, program));
        const writeInput = (file: string, bytes: Uint8Array) => fs.writeFile(file, bytes).pipe(Effect.as(file), stagingFailure);
        return Effect.fnUntraced(function* (input, { level, options: { native = {}, ...options }, check, profile, variables = {} }) {
            const folder = yield* stagingFailure(fs.makeTempDirectoryScoped());
            const settings: Record.ReadonlyRecord<string, unknown> = { ...options, ...native, check, ...(profile !== undefined && { profile: new TextEncoder().encode(profile) }) };
            const switches = yield* Effect.forEach(Record.toEntries(settings), ([key, value]) => {
                const flag = `--${String.kebabCase(key)}`;
                return Match.value(value).pipe(
                    Match.withReturnType<Effect.Effect<readonly CommandLine.Word[], PdfError>>(),
                    Match.when(true, () => Effect.succeed([flag])),
                    Match.when(Predicate.isUint8Array, (bytes) => Effect.map(writeInput(path.join(folder, key), bytes), (file) => [flag, file])),
                    Match.whenOr(Predicate.isString, Predicate.isNumber, (scalar) => Effect.succeed([flag, key === 'password' ? Redacted.make(`${scalar}`) : `${scalar}`])),
                    Match.orElse((items) => Effect.succeed(Array.isArray(items) && items.length > 0 ? [flag, items.filter(Predicate.isString).join(',')] : [])),
                );
            });
            const output = path.join(folder, 'output.pdf');
            const command = [program, ...Option.toArray(level).flatMap((target) => ['--level', target]), ...switches.flat(), ...Record.collect(variables, (name, value) => ['--var', `${name}=${value}`]).flat(), yield* writeInput(path.join(folder, 'input.pdf'), input), ...(check ? [] : [output])] as const;
            const runFailure = (cause: unknown) => PdfError.of(FAILED, CommandLine.display(command), cause);
            const result = yield* runProcess(command, { cwd: folder, accepts: Function.constTrue }).pipe(provide, Effect.mapError(runFailure));
            const code = result.status._tag === 'Exited' ? result.status.code : yield* runFailure(result.toError());
            const report = yield* Effect.fromOption(
                Array.findFirst(result.lines, (line) => decodeLine(line)),
                () => PdfError.of({ ...FAILED, code }, result.subject, result.stderr),
            );
            const pdf = check
                ? Option.none()
                : yield* fs.readFile(output).pipe(
                      Effect.asSome,
                      Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
                      Effect.mapError(runFailure),
                  );
            return { ...report, ...Record.getSomes({ pdf }) };
        });
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeConformanceEngine };
