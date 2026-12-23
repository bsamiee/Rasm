import { createRequire } from 'node:module';
import { dirname, join, relative, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { normalizePath } from '@nx/devkit';
import { hashFile } from '@nx/devkit/internal';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import type { API } from '@typescript/native/async';
import { Array, Cause, Effect, Fiber, FileSystem, Option, Record, Schema, Struct, UndefinedOr } from 'effect';
import { npmRunPathEnv } from 'npm-run-path';

// --- [TYPES] ---------------------------------------------------------------------------

const Products = Schema.fromJsonString(Schema.Record(Schema.String, Schema.String));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeProducts = Schema.decodeEffect(Products);
const encodeProducts = Schema.encodeEffect(Products);

const listEmit = Effect.fnUntraced(function* (compiler: string, cwd: string, configs: readonly string[]) {
    const library = yield* Effect.tryPromise({ try: (): Promise<{ readonly API: typeof API }> => import(pathToFileURL(createRequire(join(cwd, 'package.json')).resolve(`${compiler}/async`)).href), catch: (cause) => new Cause.UnknownError(cause, `${compiler}/async does not load from ${cwd}`) });
    const api = yield* Effect.acquireDisposable(Effect.sync(() => new library.API({ cwd })));
    return yield* Effect.forEach(
        configs,
        (config) =>
            Effect.tryPromise({
                try: () =>
                    api
                        .parseConfigFile(resolve(cwd, config))
                        .then(({ fileNames, options, projectReferences }) => api.createProgram(fileNames, { ...options, noCheck: true, noEmitOnError: false }, { projectReferences }))
                        .then((program) => program.emitToString())
                        .then(({ outputFiles }) => outputFiles.keys().toArray().toSorted()),
                catch: (cause) => new Cause.UnknownError(cause, `${compiler} lists no emit of ${config}`),
            }),
        { concurrency: 'unbounded' },
    );
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const build = executor(
    Schema.Struct({
        programs: Schema.Struct(Struct.Record(['config', 'state'], Schema.NonEmptyString))
            .pipe(Schema.NonEmptyArray)
            .annotate({ description: 'Programs compiled in order, each config relative to cwd and its private build information relative to the workspace root' }),
        emit: Schema.Struct(Struct.Record(['compiler', 'products'], Schema.NonEmptyString))
            .pipe(Schema.optionalKey)
            .annotate({ description: 'Compiler package whose API lists what the programs emit, and the workspace-relative record of those files that a later build retires dropped ones by' }),
        cwd: executor.cwd,
    }).annotate({ description: 'Compiles TypeScript programs from their retained build information, then removes each file only an earlier build emitted' }),
    function* ({ programs, emit, cwd, __unparsed__ }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const workingDir = resolve(root, cwd);
        const env = npmRunPathEnv({ cwd: workingDir });
        const compile = ({ config, state }: (typeof programs)[number]) => run(['tsc', '-p', config, '--incremental', '--tsBuildInfoFile', resolve(root, state), ...__unparsed__], { cwd: workingDir, env, stdout: 'inherit', stderr: 'inherit' });
        const read = (at: string) => fs.readFileString(resolve(root, at)).pipe(Effect.flatMap(decodeProducts), Effect.option);
        const write = (at: string, products: typeof Products.Type) =>
            fs.makeDirectory(dirname(resolve(root, at)), { recursive: true }).pipe(
                Effect.andThen(encodeProducts(products)),
                Effect.flatMap((text) => fs.writeFileString(resolve(root, at), text)),
            );
        const isIntact = (digest: string, path: string) => hashFile(join(root, path)) === digest;
        const compileEmitting = Effect.fnUntraced(function* ({ compiler, products }: NonNullable<typeof emit>) {
            const listed = yield* Effect.forkScoped(listEmit(compiler, workingDir, programs.map(Struct.get('config'))));
            const compiled = yield* Effect.forEach(
                programs,
                Effect.fnUntraced(function* (program, index) {
                    const binding = `${program.state}.json`;
                    const held = yield* read(binding);
                    yield* Option.exists(held, Record.every(isIntact)) ? Effect.void : fs.remove(resolve(root, program.state), { force: true });
                    yield* compile(program);
                    const written = Record.fromIterableWith((yield* Fiber.join(listed))[index] ?? [], (at) => [normalizePath(relative(root, at)), hashFile(at) ?? '']);
                    yield* write(binding, written);
                    return { held, written };
                }),
            );
            const current = Array.reduce(compiled, Record.empty<string, string>(), (whole, { written }) => ({ ...whole, ...written }));
            const earlier = Array.getSomes([yield* read(products), ...compiled.map(Struct.get('held'))]).flatMap(Record.toEntries);
            yield* Effect.forEach(
                earlier.filter(([path, digest]) => !Record.has(current, path) && isIntact(digest, path)),
                ([path]) => fs.remove(join(root, path), { force: true }),
                { concurrency: 'unbounded', discard: true },
            );
            yield* write(products, current);
        });
        yield* UndefinedOr.match(emit, { onUndefined: () => Effect.forEach(programs, compile, { discard: true }), onDefined: compileEmitting });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { build };
