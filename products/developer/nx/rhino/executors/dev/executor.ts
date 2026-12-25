import { executor } from '@rasm/nx/executor';
import { Array, Config, Console, Option, Schema, String } from 'effect';
import { findPlugInFolder } from '#/find-plug-in-folder';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const devExecutor = executor(Schema.Struct({ source: findPlugInFolder.option }).annotate({ description: 'Prepares the published Rhino plug-in directory for RHINO_PACKAGE_DIRS development loading' }), function* ({ source }, context) {
    const publishRoot = yield* findPlugInFolder(context, source);
    yield* findPlugInFolder.touchPlugIns(publishRoot);
    const existing = yield* Config.String('RHINO_PACKAGE_DIRS').pipe(Config.option, Config.map(Option.match({ onNone: Array.empty<string>, onSome: (raw) => raw.split(';').map(String.trim).filter(String.isNonEmpty) })));
    yield* Console.log(`RHINO_PACKAGE_DIRS=${Array.dedupe([publishRoot, ...existing]).join(';')}`);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { devExecutor };
