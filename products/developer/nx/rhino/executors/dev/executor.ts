import { homedir } from 'node:os';
import { basename, dirname, isAbsolute, join, resolve } from 'node:path';
import { platform } from 'node:process';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cause, Config, Console, DateTime, Effect, FileSystem, flow, Option, PathFilter, Predicate, Schema, String, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'manifest.yml';
const RHINO_PLUGINS = PathFilter.select('**/*.rhp');
const GH2_COMPLIANCE_CACHES = ['RhinoPluginExclude.txt', 'RhinoPluginInclude.txt'] as const;
const NEWLINE = /\r?\n/v;

// --- [COMPOSITION] ---------------------------------------------------------------------

const devRhino = executor(
    Schema.Struct({ source: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: 'Published project directory containing manifest.yml and plug-in outputs, relative to the workspace root; inferred from build outputs when omitted' }) }).annotate({ description: 'Prepares the published Rhino plug-in directory for RHINO_PACKAGE_DIRS development loading' }),
    function* ({ source }, { files, project, root }) {
        const fs = yield* FileSystem.FileSystem;
        const published = yield* UndefinedOr.match(source, {
            onDefined: (dir) => Effect.succeed(resolve(root, dir)),
            onUndefined: () =>
                files.pipe(
                    Effect.map(Array.filter((file) => basename(file) === MANIFEST)),
                    Effect.filterOrFail(Predicate.isTupleOf(1), (candidates) => NxError.of(Array.isReadonlyArrayNonEmpty(candidates) ? { _tag: 'Ambiguous', candidates } : { _tag: 'Missing', expected: `${MANIFEST} in publish output` }, project.name)),
                    Effect.map(([manifest]) => dirname(resolve(root, manifest))),
                ),
        });
        yield* fs.stat(join(published, MANIFEST)).pipe(
            Effect.filterOrFail(({ type }) => type === 'File'),
            Effect.mapError(() => new Cause.NoSuchElementError(`${published}: ${MANIFEST} missing in publish output`)),
        );
        const rhps = (yield* fs.glob(RHINO_PLUGINS, { root: published })).map((file) => join(published, file));
        yield* Array.match(rhps, {
            onEmpty: () => Effect.void,
            onNonEmpty: Effect.fnUntraced(function* (found) {
                const now = yield* DateTime.nowAsDate;
                yield* platform === 'darwin'
                    ? Effect.gen(function* () {
                          const liveHome = yield* Config.String('CFFIXED_USER_HOME').pipe(Config.option, Config.map(flow(Option.filter(isAbsolute), Option.getOrElse(homedir))));
                          const resolved = yield* Effect.forEach(found, (rhp) => Effect.andThen(fs.utimes(rhp, now, now), fs.realPath(rhp)), { concurrency: 'unbounded' });
                          const prefixes = Array.dedupe([...found, ...resolved].map((at) => `${at.toLowerCase()} (`));
                          yield* Effect.forEach(
                              GH2_COMPLIANCE_CACHES,
                              (cache) => {
                                  const cacheFile = join(liveHome, 'Library', 'Application Support', 'Grasshopper2', 'Settings', cache);
                                  return NxWorkspace.read(cacheFile).pipe(
                                      Effect.flatMap(
                                          Option.match({
                                              onNone: () => Effect.void,
                                              onSome: (text) => {
                                                  const lines = text.split(NEWLINE);
                                                  const kept = lines.filter((line) => !prefixes.some((prefix) => line.toLowerCase().startsWith(prefix)));
                                                  return kept.length === lines.length ? Effect.void : fs.writeFileString(cacheFile, kept.join(text.includes('\r\n') ? '\r\n' : '\n'));
                                              },
                                          }),
                                      ),
                                  );
                              },
                              { concurrency: 'unbounded', discard: true },
                          );
                      })
                    : Effect.forEach(found, (rhp) => fs.utimes(rhp, now, now), { concurrency: 'unbounded', discard: true });
            }),
        });
        const existing = yield* Config.String('RHINO_PACKAGE_DIRS').pipe(
            Config.option,
            Config.map(
                Option.match({
                    onNone: Array.empty<string>,
                    onSome: (raw) => raw.split(';').map(String.trim).filter(String.isNonEmpty),
                }),
            ),
        );
        yield* Console.log(`RHINO_PACKAGE_DIRS=${Array.dedupe([published, ...existing]).join(';')}`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { devRhino };
