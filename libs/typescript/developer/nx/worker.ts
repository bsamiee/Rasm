import { EventEmitter } from 'node:events';
import { existsSync, realpathSync } from 'node:fs';
import { registerHooks } from 'node:module';
import { availableParallelism } from 'node:os';
import { isAbsolute, join, posix, relative, sep } from 'node:path';
import { env } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { isMainThread, parentPort, Worker } from 'node:worker_threads';
import { readJsonFile } from '@nx/devkit';
import type { PackageJson } from '@nx/devkit/internal';
import type { RawTsconfigJsonCache } from '@nx/js/internal';
import { Array, Cause, Effect, Exit, Formatter, Function, Match, MutableRef, Number, Option, Predicate, Record, Result, Schema, Semaphore, Struct, UndefinedOr } from 'effect';
import { findImports } from 'nx/src/native';
import { paths } from '#/paths';

// --- [TYPES] ---------------------------------------------------------------------------

type ModuleEdge = readonly [url: string, specifier: string];

// --- [CONSTANTS] -----------------------------------------------------------------------

const MAX_WORKERS = Number.clamp(Math.ceil(availableParallelism() / 2), { minimum: 2, maximum: 8 });

// --- [MODELS] --------------------------------------------------------------------------

class WorkerRequest extends Schema.Opaque<WorkerRequest>()(
    Schema.Struct({
        module: Schema.String,
        task: Schema.Record(Schema.String, Schema.Unknown),
        env: Schema.Record(Schema.String, Schema.UndefinedOr(Schema.String)),
    }),
) {}

const Answer = Schema.TaggedUnion({
    Answered: { value: Schema.Unknown, loaded: Schema.Array(Schema.String) },
    Failed: { error: Schema.instanceOf(Error) },
});

// --- [SERVICES] ------------------------------------------------------------------------

const pool = {
    slots: Semaphore.makeUnsafe(MAX_WORKERS),
    lanes: new Map<string, Semaphore.Semaphore>(),
    workers: new Map<Worker, Option.Option<string>>(),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatErrorMessage = (error: unknown): string =>
    Match.value(error).pipe(
        Match.when(Error.isError, (caught) =>
            Option.fromUndefinedOr(caught.cause).pipe(
                Option.match({
                    onNone: () => caught.message,
                    onSome: (cause) => {
                        const nested = formatErrorMessage(cause);
                        return caught.message.includes(nested) ? caught.message : `${caught.message}: ${nested}`;
                    },
                }),
            ),
        ),
        Match.orElse((other) => Formatter.format(other)),
    );

const replaceEnv = (target: Record.ReadonlyRecord<string, string | undefined>) => {
    Record.keys({ ...env }).forEach((key) => {
        Reflect.deleteProperty(env, key);
    });
    Object.assign(env, Record.filter(target, Predicate.isString));
};

const answer = (worker: Worker, label: string) => {
    const failed = (cause: unknown) => new Cause.UnknownError(cause, label);
    return Effect.raceFirst(Effect.tryPromise({ try: (signal) => EventEmitter.once(worker, 'message', { signal }), catch: failed }), Effect.flatMap(Effect.tryPromise({ try: (signal) => EventEmitter.once(worker, 'exit', { signal }), catch: failed }), failed)).pipe(Effect.map(([message]: unknown[]) => message));
};

const terminate = (thread: Worker) => Effect.promise(() => thread.terminate());

const walkStaticGraph = (staticGraph: ReadonlyMap<string, ReadonlyMap<string, string>>, frontier: readonly string[], seen: ReadonlySet<string>): readonly ModuleEdge[] =>
    Array.match(frontier, {
        onEmpty: Array.empty<ModuleEdge>,
        onNonEmpty: (urls) => {
            const edges = urls.flatMap((current) => [...(staticGraph.get(current)?.entries() ?? [])]).filter(([url]) => !seen.has(url));
            const unique = Array.dedupeWith(edges, ([left], [right]) => left === right);
            const nextUrls = unique.map(([url]) => url);
            return [...unique, ...walkStaticGraph(staticGraph, nextUrls, seen.union(new Set(nextUrls)))];
        },
    });

const createCacheBuster = (param: string) => {
    const realpath = UndefinedOr.liftThrowable((at: string) => realpathSync(at));
    const [active, runs] = [MutableRef.make(Option.none<{ readonly root: string; readonly include: (real: string) => boolean }>()), MutableRef.make(0)];
    const busts = (at: string) =>
        active.pipe(
            MutableRef.get,
            Option.exists(({ root, include }) => {
                const real = realpath(at) ?? at;
                return paths.isContained(relative(root, real)) && include(real);
            }),
        );
    registerHooks({
        resolve: (specifier, context, nextResolve) => {
            const resolved = nextResolve(specifier, context);
            const url = new URL(resolved.url);
            const local = resolved.format === 'builtin' || url.protocol !== 'file:' ? Option.none() : Option.liftThrowable(fileURLToPath)(url);
            url.searchParams.set(param, `${MutableRef.get(runs)}`);
            return Option.exists(local, busts) ? { ...resolved, url: url.href } : resolved;
        },
    });
    return ({ workspaceRoot, cache = {}, include = (real) => !real.split(sep).includes('node_modules') }: { readonly workspaceRoot: string; readonly cache?: NodeJS.Dict<NodeJS.Module>; readonly include?: (real: string) => boolean }) =>
        Effect.acquireRelease(
            Effect.sync(() => {
                MutableRef.incrementAndGet(runs);
                MutableRef.set(active, Option.some({ root: realpath(workspaceRoot) ?? workspaceRoot, include }));
                Record.keys({ ...cache })
                    .filter(busts)
                    .forEach((key) => {
                        Reflect.deleteProperty(cache, key);
                    });
            }),
            () =>
                Effect.sync(() => {
                    MutableRef.set(active, Option.none());
                }),
        );
};

const findPackages = ({ workspaceRoot, file, specifiers, loaded }: { readonly workspaceRoot: string; readonly file: string; readonly specifiers: readonly string[]; readonly loaded: readonly string[] }) => {
    const scanned = Array.isReadonlyArrayEmpty(loaded) ? [] : findImports({ [paths.library.name]: loaded.map((at) => join(workspaceRoot, at)) }).flatMap((imported) => [...imported.staticImportExpressions, ...imported.dynamicImportExpressions].map((specifier) => [specifier, imported.file] as const));
    const found = [...specifiers.map((specifier) => [specifier, join(workspaceRoot, file)] as const), ...scanned].filter(([specifier]) => !specifier.startsWith('#')).flatMap(([specifier, from]) => Array.fromNullishOr(paths.findManifest(specifier, from)));
    const installed = Array.dedupe(found).filter((at) => at.split(sep).includes('node_modules'));
    const [packages, projects] = Array.partition(Array.dedupe(installed.map((at) => realpathSync(at))), (at) => {
        const { name } = readJsonFile<PackageJson>(at);
        return at.split(sep).includes('node_modules') ? Result.succeed(name) : Result.fail(name);
    });
    return { installed, packages: Array.dedupe(packages), projects: Array.dedupe(projects) };
};

const configInputs = Effect.fnUntraced(function* ({
    workspaceRoot,
    root,
    input,
    loaded,
    packages,
    folders = [root],
    codegen = 'codegen{,--*}',
    jsonCache = new Map(),
}: {
    readonly workspaceRoot: string;
    readonly root: string;
    readonly input: string;
    readonly loaded: readonly string[];
    readonly packages: readonly string[];
    readonly folders?: readonly string[];
    readonly codegen?: string;
    readonly jsonCache?: RawTsconfigJsonCache;
}) {
    const [{ walkTsconfigExtendsChain }, { getRootTsConfigFileName }] = yield* Effect.all([Effect.promise(() => import('@nx/js/internal')), Effect.promise(() => import('nx/src/plugins/js/utils/typescript'))]);
    const probes = folders.filter(paths.isWorkspacePath).map((folder) =>
        Array.span(
            [folder, ...paths.ancestors(folder)].map((at) => posix.join(at, 'tsconfig.json')),
            (at) => !existsSync(join(workspaceRoot, at)),
        ),
    );
    const extended: string[] = [];
    Array.dedupe(probes.flatMap(([, present]) => Array.take(present, 1))).forEach((config) =>
        walkTsconfigExtendsChain(
            join(workspaceRoot, config),
            (at) => {
                extended.push(paths.relativize(workspaceRoot, at));
                return 'continue';
            },
            { jsonCache },
        ),
    );
    const outside = (at: string) => paths.isWorkspacePath(at) && posix.dirname(at) !== root;
    return {
        dependsOn: [codegen, `^${codegen}`] as const,
        inputs: [
            `^${input}`,
            ...loaded.filter(outside).map((at) => posix.join('{workspaceRoot}', at)),
            ...Array.difference(Array.dedupe(extended), Array.fromNullishOr(getRootTsConfigFileName()))
                .filter(outside)
                .map((at) => ({ json: posix.join('{workspaceRoot}', at), fields: ['compilerOptions'] })),
            { dependentTasksOutputFiles: '**/*', transitive: true },
            { externalDependencies: [...packages] },
        ],
        tsconfigs: Array.dedupe([...probes.flatMap(([missing]) => missing), ...extended]).filter(paths.isWorkspacePath),
    };
});

const once = Effect.fnUntraced(function* (url: URL, workerData: unknown, label: string) {
    const worker = yield* Effect.acquireDisposable(Effect.sync(() => new Worker(url, { execArgv: ['--disable-warning=ExperimentalWarning'], workerData })));
    return yield* answer(worker, label);
}, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const evaluate = Object.assign(
    Effect.fnUntraced(function* <S extends Schema.Decoder<object>>({ worker, reply, workspaceRoot, file, task = {}, fresh = false }: { readonly worker: string; readonly reply: S; readonly workspaceRoot: string; readonly file: string; readonly task?: Record.ReadonlyRecord<string, unknown>; readonly fresh?: boolean }) {
        const entry = join(workspaceRoot, file);
        const leased = Effect.acquireRelease(
            Effect.suspend(() => {
                const parked = Array.filter(Array.fromIterable(pool.workers), ([, held]) => Option.isSome(held));
                const reused = fresh
                    ? Option.none()
                    : Option.orElse(
                          Array.findFirst(parked, ([, held]) => Option.contains(held, worker)),
                          () => Array.head(parked),
                      );
                const evicted = Option.isSome(reused) ? [] : Array.take(parked, pool.workers.size + 1 - MAX_WORKERS).map(([idle]) => idle);
                evicted.forEach((idle) => {
                    pool.workers.delete(idle);
                });
                const thread = Option.match(reused, {
                    onSome: ([held]) => held,
                    onNone: () => {
                        const spawned = new Worker(new URL(import.meta.url));
                        const forget = () => {
                            pool.workers.delete(spawned);
                        };
                        return spawned.on('error', forget).once('exit', forget);
                    },
                });
                thread.ref();
                pool.workers.set(thread, Option.none());
                return Effect.as(Effect.forEach(evicted, terminate, { discard: true }), thread);
            }),
            (thread, exit) =>
                fresh || Exit.isFailure(exit)
                    ? terminate(thread)
                    : Effect.sync(() => {
                          thread.unref();
                          pool.workers.set(thread, Option.some(worker));
                      }),
        );
        const response = yield* Effect.gen(function* () {
            const thread = yield* leased;
            thread.postMessage({ module: worker, task: { entry, workspaceRoot, ...task }, env: { ...env } } satisfies WorkerRequest);
            return yield* Effect.flatMap(answer(thread, entry), Schema.decodeUnknownEffect(Answer));
        }).pipe(
            Effect.scoped,
            Semaphore.withPermit(pool.slots),
            Semaphore.withPermits(
                pool.lanes.getOrInsertComputed(worker, () => Semaphore.makeUnsafe(Number.clamp(Math.floor(MAX_WORKERS / 2), { minimum: 1, maximum: 3 }))),
                fresh ? 0 : 1,
            ),
        );
        const envelope = yield* Answer.match(response, { Answered: (answered) => Effect.succeed(answered), Failed: ({ error }) => Effect.fail(error) });
        const decoded = yield* Schema.decodeUnknownEffect(reply)(envelope.value);
        return { ...decoded, loaded: Array.dedupe([file, ...envelope.loaded.map((at) => paths.relativize(workspaceRoot, at))]).filter(paths.isWorkspacePath) };
    }),
    {
        configInputs,
        createCacheBuster,
        env: (target: Record.ReadonlyRecord<string, string | undefined>) =>
            Effect.acquireRelease(
                Effect.sync(() => {
                    const prior = { ...env };
                    replaceEnv(target);
                    return prior;
                }),
                (prior) =>
                    Effect.sync(() => {
                        replaceEnv(prior);
                    }),
            ),
        findPackages,
        once,
    },
);

Option.match(isMainThread ? Option.none() : Option.fromNullishOr(parentPort), {
    onNone: Function.constVoid,
    onSome: (channel) => {
        const staticGraph = new Map<string, Map<string, string>>();
        const active: { edges: ModuleEdge[] } = { edges: [] };
        const fail = (error: unknown) => {
            channel.postMessage(Answer.cases.Failed.make({ error: Object.assign(new Error(formatErrorMessage(error)), Error.isError(error) ? Struct.pick(error, ['name', 'stack']) : {}) }));
        };
        registerHooks({
            resolve: (specifier, context, nextResolve) => {
                const resolved = nextResolve(specifier, context);
                active.edges.push([resolved.url, specifier]);
                Option.match(Option.fromUndefinedOr(context.parentURL).pipe(Option.filter(() => !specifier.startsWith('file://') && !isAbsolute(specifier))), {
                    onNone: Function.constVoid,
                    onSome: (parentUrl) => {
                        staticGraph.getOrInsertComputed(parentUrl, () => new Map()).set(resolved.url, specifier);
                    },
                });
                return resolved;
            },
        });
        channel.on('message', (message: unknown) => {
            Effect.runCallback(
                Effect.gen(function* () {
                    const request = yield* Schema.decodeUnknownEffect(WorkerRequest)(message);
                    const loaded = yield* Effect.promise(
                        (): Promise<{
                            readonly handle: (
                                task: Record.ReadonlyRecord<string, unknown>,
                                edges: () => readonly ModuleEdge[],
                            ) => (Record.ReadonlyRecord<string, unknown> & { readonly loaded?: readonly string[] }) | Promise<Record.ReadonlyRecord<string, unknown> & { readonly loaded?: readonly string[] }> | Effect.Effect<Record.ReadonlyRecord<string, unknown> & { readonly loaded?: readonly string[] }, Error>;
                        }> => import(request.module),
                    );
                    yield* evaluate.env(request.env);
                    active.edges = [];
                    const entryUrls = Predicate.isString(request.task['entry']) ? [pathToFileURL(request.task['entry']).href] : [];
                    const edges = () => {
                        const direct = Array.dedupeWith(
                            active.edges.filter(([url]) => !entryUrls.includes(url)),
                            ([left], [right]) => left === right,
                        );
                        const initialUrls = [...entryUrls, ...direct.map(([url]) => url)];
                        return [...direct, ...walkStaticGraph(staticGraph, initialUrls, new Set(initialUrls))];
                    };
                    const failed = (cause: unknown) => new Cause.UnknownError(cause, Predicate.isString(request.task['entry']) ? request.task['entry'] : request.module);
                    const reply = yield* Result.match(Result.try({ try: () => loaded.handle(request.task, edges), catch: failed }), {
                        onFailure: Effect.fail,
                        onSuccess: (outcome) => (Effect.isEffect(outcome) ? Effect.mapError(outcome, failed) : Effect.tryPromise({ try: () => Promise.resolve(outcome), catch: failed })),
                    });
                    return { value: Struct.omit(reply, ['loaded']), loaded: Array.dedupe([...(reply.loaded ?? []), ...Array.getSomes(edges().map(([url]) => Option.liftThrowable(fileURLToPath)(url)))]) };
                }).pipe(Effect.scoped),
                {
                    onExit: Exit.match({
                        onSuccess: ({ value, loaded }) => {
                            Result.match(
                                Result.try(() => channel.postMessage(Answer.cases.Answered.make({ value, loaded }))),
                                { onSuccess: Function.constVoid, onFailure: fail },
                            );
                        },
                        onFailure: (cause) => {
                            cause.pipe(Cause.squash, fail);
                        },
                    }),
                },
            );
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
