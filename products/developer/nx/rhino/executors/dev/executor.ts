import { relative } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { Array, Config, Console, Option, Schema, String } from 'effect';
import { Yak } from '#/yak';

// --- [COMPOSITION] ---------------------------------------------------------------------

const devExecutor = executor(Schema.Struct({ source: Yak.source }).annotate({ description: 'Prepares the published Rhino plug-in directory for RHINO_PACKAGE_DIRS development loading' }), function* ({ source }, context) {
    const { folder, distributions } = yield* Yak.published(context, source);
    yield* Yak.touchPlugIns(folder, Option.getOrUndefined(Option.map(distributions, (lists) => lists[Yak.host] ?? lists.any ?? [])));
    const existing = yield* Config.String('RHINO_PACKAGE_DIRS').pipe(Config.withDefault(''));
    const folders = Array.dedupeWith([folder, ...existing.split(';').map(String.trim).filter(String.isNonEmpty)], (left, right) => relative(left, right) === '');
    yield* Console.log(`RHINO_PACKAGE_DIRS=${folders.join(';')}`);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { devExecutor };
