
import { dirname, join, relative, resolve } from 'node:path';
import { normalizePath } from '@nx/devkit';
import { hashFile } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Effect, Fiber, FileSystem, Function, Option, Record, Schema, Struct, UndefinedOr } from 'effect';
import { npmRunPathEnv } from 'npm-run-path';

// --- [VALUES] --------------------------------------------------------------------------

const DECLARATION = /\.d\.(?:[cm]?ts|[^.\/]+\.ts)$/v;

// --- [TYPES] ---------------------------------------------------------------------------

const Emitted = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Record(Schema.String, Schema.String)));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEmitted = Schema.decodeEffect(Emitted);
const encodeEmitted = Schema.encodeEffect(Emitted);

const listEmit = Effect.fnUntraced(function* (configs: readonly string[]) {
    const { default: ts } = yield* Effect.promise(() => import('typescript'));
    const host = { ...ts.sys, onUnRecoverableConfigFileDiagnostic: Function.constVoid };
    return configs.map((config) => {
        const { options = {}, fileNames = [], projectReferences = [] } = ts.getParsedCommandLineOfConfigFile(config, {}, host) ?? {};
        const program = options.composite === true || options.noEmit === true ? undefined : ts.createProgram({ rootNames: fileNames, options, projectReferences });
        const members = program?.getSourceFiles().flatMap((file) => (program.isSourceFileFromExternalLibrary(file) ? [] : [file.fileName])) ?? fileNames;
        const sources = members.filter((file) => options.noEmit !== true && !DECLARATION.test(file));
        return sources.flatMap((file) => ts.getOutputFileNames({ options, fileNames: sources, errors: [] }, file, !ts.sys.useCaseSensitiveFileNames));
    });
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const build = executor(
    Schema.Struct({
        programs: Schema.Struct(Struct.Record(['config', 'state'], Schema.NonEmptyString))
            .pipe(Schema.NonEmptyArray)
            .annotate({ description: 'Programs compiled in order, each config relative to cwd and its build information relative to the workspace root' }),
        emitted: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Workspace-relative record of the files each program emits, which binds its build information to them and names those a later build removes' }),
        cwd: executor.cwd,
    }).annotate({ description: 'Compiles TypeScript programs on one thread each from their build information, then removes each file only an earlier build emitted' }),
    function* ({ programs, emitted, cwd, __unparsed__ }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const workingDir = resolve(root, cwd);
        const env = npmRunPathEnv({ cwd: workingDir });
        const compile = ({ config, state }: (typeof programs)[number]) => run(['tsc', '-p', config, '--singleThreaded', '--incremental', '--tsBuildInfoFile', resolve(root, state), ...__unparsed__], { cwd: workingDir, env, stdout: 'inherit', stderr: 'inherit' });
        const isIntact = (digest: string, path: string) => hashFile(join(root, path)) === digest;
        const compileEmitting = Effect.fnUntraced(function* (at: string) {
            const write = (record: typeof Emitted.Type) =>
                fs.makeDirectory(dirname(at), { recursive: true }).pipe(
                    Effect.andThen(encodeEmitted(record)),
                    Effect.flatMap((text) => fs.writeFileString(at, text)),
                );
            const listed = yield* Effect.forkScoped(listEmit(programs.map(({ config }) => resolve(workingDir, config))));
            const held = yield* fs.readFileString(at).pipe(Effect.flatMap(decodeEmitted), Effect.orElseSucceed(Record.empty<string, Record.ReadonlyRecord<string, string>>));
            const compiled = yield* Effect.reduce(
                programs,
                () => held,
                Effect.fnUntraced(function* (record, program, index) {
                    const bound = Record.get(held, program.config);
                    yield* Option.exists(bound, Record.every(isIntact)) ? Effect.void : fs.remove(resolve(root, program.state), { force: true });
                    yield* compile(program);
                    const written = Record.fromIterableWith((yield* Fiber.join(listed))[index] ?? [], (file) => [normalizePath(relative(root, file)), hashFile(file) ?? '']);
                    const next = { ...record, [program.config]: { ...Option.getOrElse(bound, Record.empty), ...written } };
                    return yield* Effect.as(write(next), next);
                }),
            );
            const current = new Set((yield* Fiber.join(listed)).flat().map((file) => NxWorkspace.relativize(root, file)));
            const retired = Record.values(compiled).flatMap((files) => Record.toEntries(files).filter(([path]) => !current.has(path)));
            yield* Array.match(retired, {
                onEmpty: () => Effect.void,
                onNonEmpty: Effect.fnUntraced(function* (files) {
                    yield* Effect.forEach(files, ([path, digest]) => (isIntact(digest, path) ? fs.remove(join(root, path)) : Effect.void), { concurrency: 'unbounded', discard: true });
                    yield* write(
                        Record.map(
                            Struct.pick(compiled, programs.map(Struct.get('config'))),
                            Record.filter((_, path) => current.has(path)),
                        ),
                    );
                }),
            });
        });
        yield* UndefinedOr.match(emitted, { onUndefined: () => Effect.forEach(programs, compile, { discard: true }), onDefined: (at) => compileEmitting(resolve(root, at)) });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { build };
