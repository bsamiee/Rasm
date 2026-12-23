import { basename, dirname, join, resolve } from 'node:path';
import { NxError } from '@rasm/nx/errors';
import { executor } from '@rasm/nx/executor';
import { Array, Cause, Config, Console, DateTime, Effect, FileSystem, Option, PathFilter, Predicate, Schema, String, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const MANIFEST = 'manifest.yml';
const RHINO_PLUGINS = PathFilter.select('**/*.rhp');

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const devRhino = executor(
    Schema.Struct({ source: Schema.optionalKey(Schema.NonEmptyString).annotate({ description: `Published project directory containing ${MANIFEST} and plug-in outputs, relative to the workspace root; inferred from build outputs when omitted` }) }).annotate({
        description: 'Prepares the published Rhino plug-in directory for RHINO_PACKAGE_DIRS development loading',
    }),
    function* ({ source }, { files, project, root }) {
        const fs = yield* FileSystem.FileSystem;
        const manifest = yield* UndefinedOr.match(source, {
            onDefined: (dir) => Effect.succeed(resolve(root, dir, MANIFEST)),
            onUndefined: () =>
                files.pipe(
                    Effect.map(Array.filter((file) => basename(file) === MANIFEST)),
                    Effect.filterOrFail(Predicate.isTupleOf(1), (candidates) => NxError.of(Array.isReadonlyArrayNonEmpty(candidates) ? { _tag: 'Ambiguous', candidates } : { _tag: 'Missing', expected: `${MANIFEST} in publish output` }, project.name)),
                    Effect.map(([file]) => resolve(root, file)),
                ),
        });
        const published = dirname(manifest);
        yield* fs.stat(manifest).pipe(
            Effect.filterOrFail(({ type }) => type === 'File'),
            Effect.mapError(() => new Cause.NoSuchElementError(`${published}: ${basename(manifest)} missing in publish output`)),
        );
        const now = yield* DateTime.nowAsDate;
        yield* Effect.forEach(yield* fs.glob(RHINO_PLUGINS, { root: published }), (file) => fs.utimes(join(published, file), now, now), { concurrency: 'unbounded', discard: true });
        const existing = yield* Config.String('RHINO_PACKAGE_DIRS').pipe(Config.option, Config.map(Option.match({ onNone: Array.empty<string>, onSome: (raw) => raw.split(';').map(String.trim).filter(String.isNonEmpty) })));
        yield* Console.log(`RHINO_PACKAGE_DIRS=${Array.dedupe([published, ...existing]).join(';')}`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { devRhino };
