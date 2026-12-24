import { join } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { Array, Config, Console, DateTime, Effect, FileSystem, Option, PathFilter, Schema, String } from 'effect';
import { publishFolder } from '#/publish-folder';

// --- [VALUES] --------------------------------------------------------------------------

const RHINO_PLUGINS = PathFilter.select('**/*.rhp');

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const devRhino = executor(Schema.Struct({ source: publishFolder.option }).annotate({ description: 'Prepares the published Rhino plug-in directory for RHINO_PACKAGE_DIRS development loading' }), function* ({ source }, context) {
    const fs = yield* FileSystem.FileSystem;
    const published = yield* publishFolder(context, source);
    const now = yield* DateTime.nowAsDate;
    yield* Effect.forEach(yield* fs.glob(RHINO_PLUGINS, { root: published }), (file) => fs.utimes(join(published, file), now, now), { concurrency: 'unbounded', discard: true });
    const existing = yield* Config.String('RHINO_PACKAGE_DIRS').pipe(Config.option, Config.map(Option.match({ onNone: Array.empty<string>, onSome: (raw) => raw.split(';').map(String.trim).filter(String.isNonEmpty) })));
    yield* Console.log(`RHINO_PACKAGE_DIRS=${Array.dedupe([published, ...existing]).join(';')}`);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { devRhino };
