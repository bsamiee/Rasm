import { findPackageJSON } from 'node:module';
import { join, relative } from 'node:path';
import { pathToFileURL } from 'node:url';
import { normalizePath } from '@nx/devkit';
import { inside, within } from '@rasm/nx/files';
import { parsed, required, type Workspace } from '@rasm/nx/inference';
import { imported } from '@rasm/nx/worker';
import { Array, Effect, Option, Schema, Struct } from 'effect';
import type { parseSync } from 'vite';

// --- [MODELS] --------------------------------------------------------------------------

const Loaded = Schema.Struct({
    page: Schema.String,
    cache: Schema.String,
    library: Schema.Boolean,
    buildable: Schema.Boolean,
    signals: Schema.Boolean,
    served: Schema.Boolean,
    written: Schema.Array(Schema.String),
    env: Schema.Struct({ directory: Schema.OptionFromNullOr(Schema.String), files: Schema.Array(Schema.String), prefixes: Schema.Array(Schema.String) }),
});
const Inspected = Schema.Struct({ stated: Schema.Boolean, env: Loaded.fields.env });

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* ({ workspaceRoot, load }: Workspace, file: string, outDir: string | undefined) {
    const at = join(workspaceRoot, file);
    const local = (to: string) => normalizePath(relative(workspaceRoot, to));
    const [built, vite] = yield* Effect.all([load(file, { at, outDir, command: 'build' }, Loaded), imported<{ readonly parseSync: typeof parseSync }>('vite', at)], { concurrency: 'unbounded' });
    const resolution = built.reply;
    const serve = yield* load(file, { at, outDir, command: 'serve' }, Inspected).pipe(Effect.when(Effect.succeed(resolution.buildable && !resolution.served)), Effect.orElseSucceed(Option.none));
    const loads = [built, ...Option.toArray(serve)];
    const loaded = Array.dedupe(loads.flatMap(Struct.get('loaded')));
    const { packages, installed } = yield* required([['vite', at], ...(yield* parsed(vite.parseSync, workspaceRoot, loaded))]);
    const folders = Array.dedupe(resolution.written.map(local));
    return {
        signals: resolution.signals,
        loaded,
        packages,
        cache: Option.getOrUndefined(Option.liftPredicate(local(resolution.cache), inside('.'))),
        installed,
        env: {
            directory: resolution.env.directory.pipe(Option.map(local), Option.filter(within), Option.getOrUndefined),
            files: Array.dedupe(loads.flatMap(({ reply }) => reply.env.files).map(local)).filter(within),
            prefixes: resolution.env.prefixes,
        },
        sources: [...loaded, local(resolution.page), ...Array.fromNullishOr(findPackageJSON(pathToFileURL(at))).map(local)],
        ...(resolution.buildable && {
            built: {
                type: resolution.library ? ('library' as const) : ('application' as const),
                folders: folders.filter((to) => !folders.some((other) => other !== to && inside(other)(to))),
                served: resolution.served || Option.exists(serve, ({ reply }) => reply.stated),
            },
        }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { read };
