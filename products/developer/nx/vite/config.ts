import { findPackageJSON } from 'node:module';
import { dirname, join, relative, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { Worker } from 'node:worker_threads';
import { normalizePath } from '@nx/devkit';
import { below, inside, parsed, required, within } from '@rasm/nx/inference';
import { imported, NxError, request } from '@rasm/nx/runtime';
import { Array, Cause, Effect, FileSystem, Option, Schema, Struct } from 'effect';
import type { parseSync } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKER = fileURLToPath(import.meta.resolve('#/worker'));
const CLOUDFLARE = { plugin: '@cloudflare/vite-plugin', output: '@cloudflare/build-output-utils' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Loaded = Schema.Struct({
    root: Schema.String,
    cache: Schema.String,
    library: Schema.Boolean,
    buildable: Schema.Boolean,
    signals: Schema.Boolean,
    served: Schema.Boolean,
    written: Schema.Array(Schema.String),
    env: Schema.Struct({ directory: Schema.OptionFromNullOr(Schema.String), files: Schema.Array(Schema.String), prefixes: Schema.Array(Schema.String) }),
    dependencies: Schema.Array(Schema.String),
}).annotate({
    description:
        'What the worker read from a Vite config through resolveConfig: the Vite root, the cacheDir its dependency pre-bundling writes, whether it builds a library, whether vite build builds anything, whether it loads the Nx ready signal, whether vite serves it, the outDir of each environment vite build builds, the envDir with the dotenv files Vite reads there in the resolved mode and the envPrefix of the variables it exposes, and every file the build load read',
});
const Inspected = Schema.Struct({ stated: Schema.Boolean, ...Struct.pick(Loaded.fields, ['env', 'dependencies']) }).annotate({ description: 'What the worker read from a Vite config resolved for vite serve: whether it declares a server or preview block, its env, and every file its load read' });
const Exported = Schema.fromJsonString(Schema.Struct({ exports: Schema.Struct({ '.': Schema.Struct({ import: Schema.String }) }) })).annotate({ description: `The import entry of the root export of ${CLOUDFLARE.output}, the package ${CLOUDFLARE.plugin} writes its Build Output tree through` });
const Emitted = Schema.Struct({ BUILD_OUTPUT_ROOT: Schema.String }).annotate({ description: `The Build Output root ${CLOUDFLARE.output} exports, relative to the Vite root, holding the root config and every Worker and Container ${CLOUDFLARE.plugin} writes beside the environment build folders` });

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = Effect.fnUntraced(function* (workspaceRoot: string, file: string, outDir: string | undefined) {
    const fs = yield* FileSystem.FileSystem;
    const at = join(workspaceRoot, file);
    const local = (to: string) => normalizePath(relative(workspaceRoot, to));
    const unloaded = NxError.of({ _tag: 'Unloaded', tool: 'vite' }, file);
    const worker = (command: 'build' | 'serve') => Effect.sync(() => new Worker(WORKER, { workerData: { at, outDir, command } }));
    const resolved = request(worker('build'), Loaded, unloaded);
    const [resolution, vite] = yield* Effect.all([resolved, imported<{ readonly parseSync: typeof parseSync }>('vite', at)], { concurrency: 'unbounded' });
    const serve = yield* request(worker('serve'), Inspected, unloaded).pipe(Effect.when(Effect.succeed(resolution.buildable && !resolution.served)), Effect.orElseSucceed(Option.none));
    const resolutions = [resolution, ...Option.toArray(serve)];
    const loaded = Array.dedupe([file, ...resolutions.flatMap(({ dependencies }) => dependencies).map(local)]).filter(within);
    const { packages, installed } = yield* required([['vite', at], ...(yield* parsed(vite.parseSync, workspaceRoot, loaded))]);
    const emitted = yield* Effect.forEach(
        packages.filter((name) => name === CLOUDFLARE.plugin),
        Effect.fnUntraced(function* (name) {
            const unresolved = (cause: unknown) => new Cause.UnknownError(cause, `${file} resolves no ${CLOUDFLARE.output} through ${name}`);
            const manifest = yield* Effect.reduce(
                [name, CLOUDFLARE.output],
                () => at,
                (from, specifier) => Option.liftThrowable(findPackageJSON)(specifier, pathToFileURL(from)).pipe(Option.flatMap(Option.fromUndefinedOr), Effect.fromOption, Effect.mapError(unresolved), Effect.flatMap(fs.realPath)),
            );
            const { exports } = yield* Effect.flatMap(fs.readFileString(manifest), Schema.decodeEffect(Exported));
            const utilities = yield* Effect.tryPromise({ try: (): Promise<unknown> => import(pathToFileURL(join(dirname(manifest), exports['.'].import)).href), catch: unresolved });
            return (yield* Schema.decodeUnknownEffect(Emitted)(utilities)).BUILD_OUTPUT_ROOT;
        }),
    );
    const folders = Array.dedupe([...resolution.written, ...emitted].map((to) => local(resolve(resolution.root, to))));
    return {
        type: resolution.library ? ('library' as const) : ('application' as const),
        signals: resolution.signals,
        served: resolution.served || Option.exists(serve, ({ stated }) => stated),
        loaded,
        packages,
        cache: Option.getOrUndefined(Option.liftPredicate(local(resolution.cache), inside('.'))),
        installed,
        env: {
            directory: resolution.env.directory.pipe(Option.map(local), Option.filter(within), Option.getOrUndefined),
            files: Array.dedupe(resolutions.flatMap(({ env }) => env.files).map(local)).filter(within),
            prefixes: resolution.env.prefixes,
        },
        sources: [...loaded, local(join(resolution.root, 'index.html')), ...Array.fromNullishOr(findPackageJSON(pathToFileURL(at))).map(local)],
        ...(resolution.buildable && { folders: folders.filter((to) => !folders.some((other) => below(other)(to))) }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { read };
