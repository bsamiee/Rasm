import { findPackageJSON } from 'node:module';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { inside, isWorkspacePath } from '@rasm/nx/files';
import type { Workspace } from '@rasm/nx/inference';
import { Array, Effect, Option, Struct } from 'effect';
import type { evaluate } from '#/worker';

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* ({ workspaceRoot, load, relativize, findPackages }: Workspace, file: string, outDir: string | undefined) {
    const build = yield* load<typeof evaluate>(file, { outDir, command: 'build' });
    const { page, cache, library, buildable, signals, served, written, env } = build;
    const serve = yield* load<typeof evaluate>(file, { outDir, command: 'serve' }).pipe(Effect.when(Effect.succeed(buildable && !served)), Effect.orElseSucceed(Option.none));
    const loads = [build, ...Option.toArray(serve)];
    const loaded = Array.dedupe(loads.flatMap(Struct.get('loaded')));
    const { packages, installed } = findPackages(file, ['vite'], loaded);
    const folders = Array.dedupe(written.map(relativize));
    return {
        signals,
        loaded,
        packages,
        cache: Option.getOrUndefined(Option.liftPredicate(relativize(cache), inside('.'))),
        installed: Array.dedupe([...installed, ...loads.map(Struct.get('env')).flatMap(Struct.get('files'))]),
        env: { directory: Option.fromUndefinedOr(env.directory).pipe(Option.map(relativize), Option.filter(isWorkspacePath), Option.getOrUndefined), prefixes: env.prefixes },
        sources: [...loaded, relativize(page), ...Array.fromNullishOr(findPackageJSON(pathToFileURL(join(workspaceRoot, file)))).map(relativize)],
        ...(buildable && {
            built: {
                type: library ? ('library' as const) : ('application' as const),
                folders: folders.filter((to) => !folders.some((other) => other !== to && inside(other)(to))),
                served: loads.some(Struct.get('served')),
            },
        }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { read };
