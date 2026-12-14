import { dirname, join, relative, resolve, sep } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Option, PathFilter, Predicate, Schema, Struct } from 'effect';
import { npmRunPathEnv } from 'npm-run-path';

// --- [MODELS] --------------------------------------------------------------------------

const RootEntry = Schema.Union([Schema.Finite, Schema.Tuple([Schema.Finite, Schema.Finite])]);

const InfoBody = Schema.Struct({
    fileNames: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    root: RootEntry.pipe(Schema.Array, Schema.optionalKey),
    options: Schema.optionalKey(
        Schema.Struct({
            rootDir: Schema.optionalKey(Schema.String),
            outDir: Schema.optionalKey(Schema.String),
            declarationDir: Schema.optionalKey(Schema.String),
        }),
    ),
});

const BuildInfo = Schema.fromJsonString(
    Schema.Struct({
        ...InfoBody.fields,
        program: Schema.optionalKey(InfoBody),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeBuildInfo = Schema.decodeUnknownOption(BuildInfo);
const isBuildInfo = (file: string): boolean => file.endsWith('.tsbuildinfo');
const normalize = (file: string): string => file.split(sep).join('/');

const stemsFor = (files: readonly string[], roots: readonly string[]): ReadonlySet<string> =>
    new Set(
        files.flatMap((file) =>
            roots.flatMap((base) => {
                const rel = normalize(relative(base, file));
                return rel === '' || rel.startsWith('../') || rel === '..' ? [] : [rel.replace(/\.(?:[cm]?tsx?|jsx?|[cm]?js|json)$/iu, '')];
            }),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const build = executor(
    Schema.Struct({
        commands: Schema.String.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray).annotate({ description: 'TypeScript compiler commands run serially from cwd' }),
        stale: executor.defaulted(Schema.Array(Schema.String), [], 'Relative output globs removed inside cwd before compiling so deleted sources leave no stale artifacts'),
        cwd: executor.cwd,
    }).annotate({
        description: 'Removes declared stale TypeScript emit globs, then compiles one or more TypeScript programs',
    }),
    function* ({ commands, stale, cwd, __unparsed__ }, { root }) {
        const fs = yield* FileSystem.FileSystem;
        const workingDir = resolve(root, cwd);
        const patterns = Array.dedupe(
            stale.map((pattern) => {
                const prefix = pattern.split(/[*?[{]/u)[0]?.replace(/\/+$/u, '') ?? '';
                return prefix === '' ? '**/*.tsbuildinfo' : `${prefix}/**/*.tsbuildinfo`;
            }),
        );
        const readInfos = () =>
            Array.isReadonlyArrayNonEmpty(patterns)
                ? fs.glob(PathFilter.select([...patterns, '!node_modules/**']), { root: workingDir }).pipe(
                      Effect.flatMap((files) =>
                          Effect.forEach(
                              files,
                              (file) => {
                                  const infoPath = join(workingDir, file);
                                  return fs.readFileString(infoPath).pipe(
                                      Effect.option,
                                      Effect.map(
                                          Option.flatMap((text) =>
                                              decodeBuildInfo(text).pipe(
                                                  Option.map((decoded) => {
                                                      const body = decoded.program ?? decoded;
                                                      const base = dirname(infoPath);
                                                      const fileNames = body.fileNames ?? [];
                                                      const sources = (body.root ?? [])
                                                          .flatMap((entry) => (Predicate.isNumber(entry) ? Array.fromNullishOr(fileNames[entry - 1]) : Array.makeBy(Math.max(0, entry[1] - entry[0] + 1), (offset) => fileNames[entry[0] - 1 + offset]).filter(Predicate.isNotUndefined)))
                                                          .map((entry) => resolve(base, entry));
                                                      const dirs = sources.flatMap((entry) => (/\.d\.[cm]?ts$/iu.test(entry) ? [] : [dirname(entry).split(sep)]));
                                                      const sharedDir = Array.match(dirs, {
                                                          onEmpty: () => workingDir,
                                                          onNonEmpty: ([first, ...rest]) =>
                                                              Array.match(
                                                                  rest.reduce((prefix, parts) => {
                                                                      const end = prefix.findIndex((part, index) => index >= parts.length || part !== parts[index]);
                                                                      return end === -1 ? prefix : prefix.slice(0, end);
                                                                  }, first),
                                                                  {
                                                                      onEmpty: () => workingDir,
                                                                      onNonEmpty: (parts) => {
                                                                          const joined = parts.join(sep);
                                                                          return joined === '' ? sep : joined;
                                                                      },
                                                                  },
                                                              ),
                                                      });
                                                      const sourceRoots = Array.dedupe([...Array.fromNullishOr(body.options?.rootDir).map((dir) => resolve(base, dir)), sharedDir, workingDir]);
                                                      const emitDirs = Array.dedupe([...Array.fromNullishOr(body.options?.outDir).map((dir) => resolve(base, dir)), ...Array.fromNullishOr(body.options?.declarationDir).map((dir) => resolve(base, dir)), base]);
                                                      return { sources, sourceRoots, emitDirs };
                                                  }),
                                              ),
                                          ),
                                      ),
                                  );
                              },
                              { concurrency: 'unbounded' },
                          ),
                      ),
                      Effect.map(Array.getSomes),
                  )
                : Effect.succeed([]);
        const beforeInfos = yield* readInfos();
        const beforeSources = new Set(beforeInfos.flatMap(Struct.get('sources')));
        yield* beforeSources.size === 0 && stale.length > 0
            ? fs.glob(PathFilter.select(stale), { root: workingDir }).pipe(Effect.flatMap((files) => Effect.forEach(files.filter(Predicate.not(isBuildInfo)), (file) => fs.remove(join(workingDir, file), { force: true }), { concurrency: 'unbounded', discard: true })))
            : Effect.void;
        yield* Effect.forEach(commands, (command) => run(Array.appendAll(command, __unparsed__), { cwd: workingDir, env: npmRunPathEnv({ cwd: workingDir }), stdout: 'inherit', stderr: 'inherit' }), { discard: true });
        yield* beforeSources.size > 0 && stale.length > 0
            ? Effect.gen(function* () {
                  const afterInfos = yield* readInfos();
                  const afterSources = new Set(afterInfos.flatMap(Struct.get('sources')));
                  const removed = [...beforeSources.difference(afterSources)];
                  yield* removed.length > 0
                      ? Effect.gen(function* () {
                            const sourceRoots = Array.dedupe([...beforeInfos, ...afterInfos].flatMap(Struct.get('sourceRoots')));
                            const emitDirs = Array.dedupe([...beforeInfos, ...afterInfos].flatMap(Struct.get('emitDirs')));
                            const removedStems = stemsFor(removed, sourceRoots);
                            const keptStems = stemsFor([...afterSources], sourceRoots);
                            const candidates = (yield* fs.glob(PathFilter.select(stale), { root: workingDir })).filter(Predicate.not(isBuildInfo));
                            const orphaned = candidates.filter((file) => {
                                const absolute = join(workingDir, file);
                                const fileStems = emitDirs.flatMap((base) => {
                                    const rel = normalize(relative(base, absolute));
                                    return rel === '' || rel.startsWith('../') || rel === '..' ? [] : [rel.replace(/\.(?:d\.[cm]?ts(?:\.map)?|[cm]?js(?:\.map)?|jsx(?:\.map)?|json)$/iu, '')];
                                });
                                return fileStems.some((stem) => removedStems.has(stem)) && !fileStems.some((stem) => keptStems.has(stem));
                            });
                            yield* Effect.forEach(orphaned, (file) => fs.remove(join(workingDir, file), { force: true }), { concurrency: 'unbounded', discard: true });
                        })
                      : Effect.void;
              })
            : Effect.void;
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { build };
