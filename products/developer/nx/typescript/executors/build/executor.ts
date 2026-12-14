import { dirname, join, relative, resolve, sep } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { run } from '@rasm/process/child/run';
import { Array, Effect, FileSystem, Option, PathFilter, Predicate, Schema, Struct } from 'effect';
import { npmRunPathEnv } from 'npm-run-path';

// --- [MODELS] --------------------------------------------------------------------------

const InfoBody = Schema.Struct({
    fileNames: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    root: Schema.Union([Schema.Finite, Schema.Tuple([Schema.Finite, Schema.Finite])]).pipe(Schema.Array, Schema.optionalKey),
    options: Schema.optionalKey(Schema.Struct(Struct.Record(['rootDir', 'outDir', 'declarationDir'], Schema.optionalKey(Schema.String)))),
});
const decodeBuildInfo = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Struct({ ...InfoBody.fields, program: Schema.optionalKey(InfoBody) })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const isBuildInfo = (file: string): boolean => file.endsWith('.tsbuildinfo');
const stemsFor = (files: readonly string[], roots: readonly string[], ext: RegExp): readonly string[] =>
    files.flatMap((file) =>
        roots.flatMap((base) => {
            const rel = relative(base, file).split(sep).join('/');
            return rel === '' || rel.startsWith('../') || rel === '..' ? [] : [rel.replace(ext, '')];
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const build = executor(
    Schema.Struct({
        commands: Schema.String.pipe(Schema.NonEmptyArray, Schema.NonEmptyArray).annotate({ description: 'TypeScript compiler commands run serially from cwd' }),
        stale: executor.defaulted(Schema.Array(Schema.String), [], 'Relative output globs removed inside cwd before compiling so deleted sources leave no stale artifacts'),
        cwd: executor.cwd,
    }).annotate({ description: 'Removes declared stale TypeScript emit globs, then compiles one or more TypeScript programs' }),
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
                      Effect.flatMap(
                          Effect.forEach(
                              (file) => {
                                  const infoPath = join(workingDir, file);
                                  return fs.readFileString(infoPath).pipe(
                                      Effect.option,
                                      Effect.map(
                                          Option.flatMap((text) =>
                                              Option.map(decodeBuildInfo(text), (decoded) => {
                                                  const body = decoded.program ?? decoded;
                                                  const base = dirname(infoPath);
                                                  const fileNames = body.fileNames ?? [];
                                                  const sources = (body.root ?? [])
                                                      .flatMap((entry) => (Predicate.isNumber(entry) ? Array.fromNullishOr(fileNames[entry - 1]) : Array.makeBy(Math.max(0, entry[1] - entry[0] + 1), (offset) => fileNames[entry[0] - 1 + offset]).filter(Predicate.isNotUndefined)))
                                                      .map((entry) => resolve(base, entry));
                                                  const dirs = sources.flatMap((entry) => (/\.d\.[cm]?ts$/iu.test(entry) ? [] : [dirname(entry).split(sep)]));
                                                  const shared = Array.match(dirs, {
                                                      onEmpty: () => workingDir,
                                                      onNonEmpty: ([first, ...rest]) => {
                                                          const common = rest.reduce((prefix, parts) => {
                                                              const end = prefix.findIndex((part, index) => index >= parts.length || part !== parts[index]);
                                                              return end === -1 ? prefix : prefix.slice(0, end);
                                                          }, first);
                                                          const joined = common.join(sep);
                                                          const nonEmpty = joined === '' ? sep : joined;
                                                          return common.length === 0 ? workingDir : nonEmpty;
                                                      },
                                                  });
                                                  return {
                                                      sources,
                                                      sourceRoots: Array.dedupe([...Array.fromNullishOr(body.options?.rootDir).map((dir) => resolve(base, dir)), shared, workingDir]),
                                                      emitDirs: Array.dedupe([...Array.fromNullishOr(body.options?.outDir).map((dir) => resolve(base, dir)), ...Array.fromNullishOr(body.options?.declarationDir).map((dir) => resolve(base, dir)), base]),
                                                  };
                                              }),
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
        const removeOutputs = (files: readonly string[]) => Effect.forEach(files, (file) => fs.remove(join(workingDir, file), { force: true }), { concurrency: 'unbounded', discard: true });
        const beforeInfos = yield* readInfos();
        const beforeSources = new Set(beforeInfos.flatMap(Struct.get('sources')));
        yield* beforeSources.size === 0 && stale.length > 0 ? fs.glob(PathFilter.select(stale), { root: workingDir }).pipe(Effect.flatMap((files) => removeOutputs(files.filter(Predicate.not(isBuildInfo))))) : Effect.void;
        yield* Effect.forEach(commands, (command) => run(Array.appendAll(command, __unparsed__), { cwd: workingDir, env: npmRunPathEnv({ cwd: workingDir }), stdout: 'inherit', stderr: 'inherit' }), { discard: true });
        const afterInfos = beforeSources.size > 0 && stale.length > 0 ? yield* readInfos() : [];
        const afterSources = new Set(afterInfos.flatMap(Struct.get('sources')));
        const removed = beforeSources.size > 0 && stale.length > 0 ? [...beforeSources.difference(afterSources)] : [];
        yield* removed.length > 0
            ? Effect.gen(function* () {
                  const sourceRoots = Array.dedupe([...beforeInfos, ...afterInfos].flatMap(Struct.get('sourceRoots')));
                  const emitDirs = Array.dedupe([...beforeInfos, ...afterInfos].flatMap(Struct.get('emitDirs')));
                  const removedStems = new Set(stemsFor(removed, sourceRoots, /\.(?:[cm]?tsx?|jsx?|[cm]?js|json)$/iu));
                  const keptStems = new Set(stemsFor([...afterSources], sourceRoots, /\.(?:[cm]?tsx?|jsx?|[cm]?js|json)$/iu));
                  const candidates = (yield* fs.glob(PathFilter.select(stale), { root: workingDir })).filter(Predicate.not(isBuildInfo));
                  yield* removeOutputs(
                      candidates.filter((file) => {
                          const fileStems = stemsFor([join(workingDir, file)], emitDirs, /\.(?:d\.[cm]?ts(?:\.map)?|[cm]?js(?:\.map)?|jsx(?:\.map)?|json)$/iu);
                          return fileStems.some((stem) => removedStems.has(stem)) && !fileStems.some((stem) => keptStems.has(stem));
                      }),
                  );
              })
            : Effect.void;
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { build };
