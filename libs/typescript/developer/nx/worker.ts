import { existsSync, realpathSync } from 'node:fs';
import { registerHooks } from 'node:module';
import { availableParallelism } from 'node:os';
import { isAbsolute, join, posix, relative, sep } from 'node:path';
import process, { env } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { isMainThread, parentPort, Worker } from 'node:worker_threads';
import { readJsonFile } from '@nx/devkit';
import type { PackageJson } from '@nx/devkit/internal';
import type { RawTsconfigJsonCache, walkTsconfigExtendsChain } from '@nx/js/internal';
import { Array, Cause, Effect, Exit, Formatter, Function, Match, Number, Option, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { findImports } from 'nx/src/native';
import type { getRootTsConfigFileName } from 'nx/src/plugins/js/utils/typescript';
import { paths } from '#/paths';

// --- [TYPES] ---------------------------------------------------------------------------

type ModuleEdge = readonly [url: string, specifier: string];

type WorkerEvaluator<Task = unknown, Reply extends object = object> = (task: Task, edges: () => readonly ModuleEdge[]) => Reply | Promise<Reply> | Effect.Effect<Reply, Error>;

interface LoadedWorkerModule {
    readonly evaluate?: WorkerEvaluator<Record.ReadonlyRecord<string, unknown>, Record<string, unknown> & { readonly loaded?: readonly string[] }>;
}

type WorkerResponse = { readonly id: number; readonly ok: true; readonly value: Envelope } | { readonly id: number; readonly ok: false; readonly error: Error };

interface PendingJob {
    readonly request: WorkerRequest;
    readonly fresh: boolean;
    readonly resolve: (value: unknown) => void;
    readonly reject: (error: Error) => void;
}

interface IdleWorker {
    readonly worker: Worker;
    readonly lastModule: string;
    readonly detach: () => void;
}

interface ConfigInputsOptions {
    readonly workspaceRoot: string;
    readonly root: string;
    readonly input: string;
    readonly loaded: readonly string[];
    readonly packages: readonly string[];
    readonly folders?: readonly string[];
    readonly codegen?: string;
    readonly jsonCache?: RawTsconfigJsonCache;
}

interface ConfigInputTools {
    readonly walkTsconfigExtendsChain: typeof walkTsconfigExtendsChain;
    readonly getRootTsConfigFileName: typeof getRootTsConfigFileName;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MAX_WORKERS = Number.clamp(Math.ceil(availableParallelism() / 2), { minimum: 2, maximum: 8 });
const MAX_REUSABLE_PER_MODULE = Number.clamp(Math.floor(MAX_WORKERS / 2), { minimum: 1, maximum: 3 });
const DEFAULT_CODEGEN = 'codegen{,--*}';

// --- [MODELS] --------------------------------------------------------------------------

class Envelope extends Schema.Opaque<Envelope>()(
    Schema.Struct({
        value: Schema.Unknown,
        loaded: Schema.Array(Schema.String),
    }),
) {}

class WorkerRequest extends Schema.Opaque<WorkerRequest>()(
    Schema.Struct({
        id: Schema.Int,
        module: Schema.String,
        task: Schema.Record(Schema.String, Schema.Unknown),
        env: Schema.Record(Schema.String, Schema.UndefinedOr(Schema.String)),
    }),
) {}

// --- [SERVICES] ------------------------------------------------------------------------

const pool: {
    readonly idle: IdleWorker[];
    active: number;
    readonly reusableByModule: Map<string, number>;
    nextId: number;
    readonly queue: PendingJob[];
} = {
    idle: [],
    active: 0,
    reusableByModule: new Map(),
    nextId: 1,
    queue: [],
};

const loadConfigInputTools = Function.memoize((_key: object): Promise<ConfigInputTools> =>
    Promise.all([import('@nx/js/internal'), import('nx/src/plugins/js/utils/typescript')]).then(([{ walkTsconfigExtendsChain }, { getRootTsConfigFileName }]) => ({
        walkTsconfigExtendsChain,
        getRootTsConfigFileName,
    })),
);

const toolsKey = {};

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

const toPlainError = (error: unknown): Error => {
    const plain = new Error(formatErrorMessage(error));
    return Match.value(error).pipe(
        Match.when(Error.isError, (caught) => Object.assign(plain, { name: caught.name, ...(caught.stack !== undefined && { stack: caught.stack }) })),
        Match.orElse(() => plain),
    );
};

const applyEnv = (target: Record.ReadonlyRecord<string, string | undefined>) => {
    Record.keys({ ...env })
        .filter((key) => !(key in target) || target[key] === undefined)
        .forEach((key) => {
            Reflect.deleteProperty(env, key);
        });
    Record.toEntries(target)
        .filter((entry): entry is [string, string] => entry[1] !== undefined)
        .forEach(([key, value]) => {
            Reflect.set(env, key, value);
        });
};

const defaultInclude = (real: string) => !real.split(sep).includes('node_modules');

const createCacheBuster = (param: string) => {
    const safeRealpath = UndefinedOr.liftThrowable((at: string) => realpathSync(at));
    const toFilePath = UndefinedOr.liftThrowable(fileURLToPath);
    let nextRunId = 0;
    let activeRun: { readonly id: number; readonly root: string; readonly include: (real: string) => boolean } | null = null;
    const shouldBust = (run: { readonly id: number; readonly root: string; readonly include: (real: string) => boolean }, filePath: string): boolean => {
        const real = safeRealpath(filePath) ?? filePath;
        return paths.isContained(relative(run.root, real)) && run.include(real);
    };
    const bustUrl = (resolvedUrl: string, run: { readonly id: number; readonly root: string }): string => {
        const url = new URL(resolvedUrl);
        url.searchParams.set(param, `${run.id}`);
        return url.href;
    };
    registerHooks({
        resolve: (specifier, context, nextResolve) => {
            const resolved = nextResolve(specifier, context);
            const run = activeRun;
            const filePath = run !== null && resolved.format !== 'builtin' && resolved.url.startsWith('file:') ? toFilePath(resolved.url) : undefined;
            return run !== null && filePath !== undefined && shouldBust(run, filePath) ? { ...resolved, url: bustUrl(resolved.url, run) } : resolved;
        },
    });
    return (workspaceRoot: string, requireCache?: NodeJS.Dict<NodeJS.Module>, include: (real: string) => boolean = defaultInclude) =>
        Effect.acquireRelease(
            Effect.sync(() => {
                nextRunId += 1;
                const current = { id: nextRunId, root: safeRealpath(workspaceRoot) ?? workspaceRoot, include };
                activeRun = current;
                Option.match(Option.fromUndefinedOr(requireCache), {
                    onNone: Function.constVoid,
                    onSome: (cache) => {
                        Record.keys({ ...cache })
                            .filter((key) => shouldBust(current, key))
                            .forEach((key) => {
                                Reflect.deleteProperty(cache, key);
                            });
                    },
                });
            }),
            () =>
                Effect.sync(() => {
                    activeRun = null;
                }),
        );
};

const canStart = (job: PendingJob): boolean => job.fresh || (pool.reusableByModule.get(job.request.module) ?? 0) < MAX_REUSABLE_PER_MODULE;

const markBusy = (job: PendingJob) => (job.fresh ? undefined : pool.reusableByModule.set(job.request.module, (pool.reusableByModule.get(job.request.module) ?? 0) + 1));

const unmarkBusy = (job: PendingJob) => {
    const decrement = () => {
        const remaining = (pool.reusableByModule.get(job.request.module) ?? 0) - 1;
        return remaining > 0 ? pool.reusableByModule.set(job.request.module, remaining) : pool.reusableByModule.delete(job.request.module);
    };
    return job.fresh ? undefined : decrement();
};

const takeIdle = (module: string): Option.Option<IdleWorker> => {
    const preferred = pool.idle.findLastIndex((entry) => entry.lastModule === module);
    return Option.fromUndefinedOr(preferred === -1 ? pool.idle.pop() : pool.idle.splice(preferred, 1)[0]);
};

const parkWorker = (worker: Worker, lastModule: string) => {
    const onIdleEnd = () => {
        entry.detach();
        const index = pool.idle.indexOf(entry);
        const remove = () => {
            pool.idle.splice(index, 1);
            pool.active = Math.max(0, pool.active - 1);
            drainQueue();
        };
        (index === -1 ? Function.constVoid : remove)();
    };
    const entry: IdleWorker = {
        worker,
        lastModule,
        detach: () => {
            worker.off('error', onIdleEnd);
            worker.off('exit', onIdleEnd);
        },
    };
    worker.once('error', onIdleEnd);
    worker.once('exit', onIdleEnd);
    worker.unref();
    pool.idle.push(entry);
};

const evictIdle = (entry: IdleWorker) => {
    entry.detach();
    entry.worker.terminate().catch(() => null);
};

const spawnForJob = (index: number, job: PendingJob) => {
    const startNext = (worker: Worker) => {
        pool.queue.splice(index, 1);
        dispatchJob(worker, job);
        drainQueue();
    };
    const spawnFresh = () => {
        pool.active += 1;
        startNext(new Worker(new URL(import.meta.url)));
    };
    const evictAndSpawn = () =>
        Option.match(job.fresh ? Option.fromUndefinedOr(pool.idle.pop()) : Option.none(), {
            onNone: Function.constVoid,
            onSome: (evicted) => {
                evictIdle(evicted);
                startNext(new Worker(new URL(import.meta.url)));
            },
        });
    Option.match(job.fresh ? Option.none() : takeIdle(job.request.module), {
        onSome: (reused) => {
            reused.detach();
            startNext(reused.worker);
        },
        onNone: () => (pool.active < MAX_WORKERS ? spawnFresh() : evictAndSpawn()),
    });
};

const drainQueue = (): void => {
    const index = pool.queue.findIndex(canStart);
    Option.match(index === -1 ? Option.none() : Option.fromUndefinedOr(pool.queue[index]), {
        onNone: Function.constVoid,
        onSome: (job) => spawnForJob(index, job),
    });
};

const releaseWorker = (worker: Worker, job: PendingJob) => {
    const terminateFresh = () => {
        pool.active = Math.max(0, pool.active - 1);
        worker.terminate().catch(() => null);
        drainQueue();
    };
    const handoffReusable = () => {
        const sameModule = pool.queue.findIndex((entry) => !entry.fresh && entry.request.module === job.request.module && canStart(entry));
        const anyReusable = sameModule === -1 ? pool.queue.findIndex((entry) => !entry.fresh && canStart(entry)) : sameModule;
        Option.match(anyReusable === -1 ? Option.none() : Option.fromUndefinedOr(pool.queue.splice(anyReusable, 1)[0]), {
            onNone: () => {
                parkWorker(worker, job.request.module);
                drainQueue();
            },
            onSome: (next) => {
                dispatchJob(worker, next);
            },
        });
    };
    (job.fresh ? terminateFresh : handoffReusable)();
};

const dispatchJob = (worker: Worker, job: PendingJob) => {
    markBusy(job);
    worker.ref();
    const cleanup = () => {
        worker.off('message', onMessage);
        worker.off('error', onCrash);
        worker.off('exit', onCrash);
    };
    const handleMatch = (message: WorkerResponse) => {
        cleanup();
        unmarkBusy(job);
        releaseWorker(worker, job);
        (message.ok ? () => job.resolve(message.value) : () => job.reject(message.error))();
    };
    const onMessage = (message: WorkerResponse) => (message.id === job.request.id ? handleMatch(message) : undefined);
    const onCrash = (cause: unknown) => {
        cleanup();
        unmarkBusy(job);
        pool.active = Math.max(0, pool.active - 1);
        const label = Predicate.isString(job.request.task['entry']) ? job.request.task['entry'] : job.request.module;
        job.reject(new Cause.UnknownError(cause, `${label}: worker terminated before answering`));
        drainQueue();
    };
    worker.on('message', onMessage);
    worker.once('error', onCrash);
    worker.once('exit', onCrash);
    worker.postMessage(job.request);
};

const enqueue = (module: string, task: Record.ReadonlyRecord<string, unknown>, fresh = false) =>
    Effect.callback<unknown, Error>((resume) => {
        const id = pool.nextId;
        pool.nextId += 1;
        const job: PendingJob = {
            request: { id, module, task, env: { ...env } },
            fresh,
            resolve: (value) => {
                resume(Effect.succeed(value));
            },
            reject: (error) => {
                resume(Effect.fail(error));
            },
        };
        pool.queue.push(job);
        drainQueue();
        return Effect.sync(() => {
            const index = pool.queue.indexOf(job);
            return index === -1 ? undefined : pool.queue.splice(index, 1);
        });
    });

const runOnce = Effect.fnUntraced(function* (url: URL, workerData: unknown, label: string, execArgv: readonly string[] = ['--disable-warning=ExperimentalWarning']) {
    const failed = (cause: unknown) => new Cause.UnknownError(cause, label);
    const worker = yield* Effect.acquireDisposable(Effect.sync(() => new Worker(url, { execArgv: [...execArgv], workerData })));
    return yield* Effect.callback<unknown, Cause.UnknownError>((resume) => {
        const cleanup = () => {
            worker.off('message', onMessage);
            worker.off('error', onFail);
            worker.off('exit', onFail);
        };
        const onMessage = (value: unknown) => {
            cleanup();
            resume(Effect.succeed(value));
        };
        const onFail = (cause: unknown) => {
            cleanup();
            resume(Effect.fail(failed(cause)));
        };
        worker.once('message', onMessage);
        worker.once('error', onFail);
        worker.once('exit', onFail);
        return Effect.sync(cleanup);
    });
}, Effect.scoped);

const findPackages = (workspaceRoot: string, file: string, specifiers: readonly string[], files: readonly string[] = []) => {
    const entry = join(workspaceRoot, file);
    const scanned = files.length === 0 ? [] : findImports({ [paths.library.name]: files.map((at) => join(workspaceRoot, at)) }).flatMap(({ file: from, staticImportExpressions, dynamicImportExpressions }) => [...staticImportExpressions, ...dynamicImportExpressions].map((specifier) => [specifier, from] as const));
    const found = [...specifiers.map((specifier) => [specifier, entry] as const), ...scanned].filter(([specifier]) => !specifier.startsWith('#')).flatMap(([specifier, from]) => Array.fromNullishOr(paths.findManifest(specifier, from)));
    const installed = Array.dedupe(found).filter((at) => at.split(sep).includes('node_modules'));
    const [packages, projects] = Array.partition(Array.dedupe(installed.map((at) => realpathSync(at))), (at) => {
        const { name } = readJsonFile<PackageJson>(at);
        return at.split(sep).includes('node_modules') ? Result.succeed(name) : Result.fail(name);
    });
    return { installed, packages: Array.dedupe(packages), projects: Array.dedupe(projects) };
};

const configInputs = Effect.fnUntraced(function* ({ workspaceRoot, root, input, loaded, packages, folders = [root], codegen = DEFAULT_CODEGEN, jsonCache = new Map() }: ConfigInputsOptions) {
    const { walkTsconfigExtendsChain, getRootTsConfigFileName } = yield* Effect.tryPromise({
        try: () => loadConfigInputTools(toolsKey),
        catch: (cause) => new Cause.UnknownError(cause, 'Failed to load @nx/js/internal and Nx typescript utilities'),
    });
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

const evaluateTask = Effect.fnUntraced(function* <S extends Schema.Decoder<object>>(workerModule: string, workspaceRoot: string, file: string, reply: S, task: Record.ReadonlyRecord<string, unknown> = {}, options?: { readonly fresh?: boolean }) {
    const raw = yield* enqueue(workerModule, { entry: join(workspaceRoot, file), workspaceRoot, ...task }, options?.fresh === true);
    const envelope = yield* Schema.decodeUnknownEffect(Envelope)(raw);
    const decoded = yield* Schema.decodeUnknownEffect(reply)(envelope.value);
    return {
        ...decoded,
        loaded: Array.dedupe([file, ...envelope.loaded.map((at) => paths.relativize(workspaceRoot, at))]).filter(paths.isWorkspacePath),
    };
});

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

// --- [COMPOSITION] ---------------------------------------------------------------------

const evaluate = Object.assign(evaluateTask, { applyEnv, configInputs, createCacheBuster, findPackages, isContained: paths.isContained, once: runOnce });

Option.match(isMainThread ? Option.none() : Option.fromNullishOr(parentPort), {
    onNone: Function.constVoid,
    onSome: (channel) => {
        const staticGraph = new Map<string, Map<string, string>>();
        const active: { edges: ModuleEdge[] } = { edges: [] };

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

        const collectEdges = (entryPath: unknown): readonly ModuleEdge[] => {
            const entryUrls = Predicate.isString(entryPath) ? [pathToFileURL(entryPath).href] : [];
            const direct = Array.dedupeWith(
                active.edges.filter(([url]) => !entryUrls.includes(url)),
                ([left], [right]) => left === right,
            );
            const initialUrls = [...entryUrls, ...direct.map(([url]) => url)];
            return [...direct, ...walkStaticGraph(staticGraph, initialUrls, new Set(initialUrls))];
        };

        const runRequest = Effect.fnUntraced(function* (raw: unknown) {
            const { id, module, task, env: requestEnv } = yield* Schema.decodeUnknownEffect(WorkerRequest)(raw);
            const loaded = yield* Effect.tryPromise({
                try: (): Promise<LoadedWorkerModule> => import(pathToFileURL(module).href),
                catch: (cause) => new Cause.UnknownError(cause, `Failed to import worker module ${module}`),
            });
            const evaluator = yield* Option.fromUndefinedOr(loaded.evaluate).pipe(
                Option.filter((fn) => Predicate.isFunction(fn)),
                Effect.fromOption(() => new Cause.IllegalArgumentError(`${module} exports no evaluator function`)),
            );
            const priorEnv = { ...env };
            applyEnv(requestEnv);
            active.edges = [];
            const edges = () => collectEdges(task['entry']);
            const label = Predicate.isString(task['entry']) ? task['entry'] : module;
            const failed = (cause: unknown) => new Cause.UnknownError(cause, `Worker evaluation failed for ${label}`);
            const reply = yield* Effect.suspend(() =>
                Result.match(
                    Result.try({
                        try: () => evaluator(task, edges),
                        catch: failed,
                    }),
                    {
                        onFailure: Effect.fail,
                        onSuccess: (outcome) => (Effect.isEffect(outcome) ? Effect.mapError(outcome, failed) : Effect.tryPromise({ try: () => Promise.resolve(outcome), catch: failed })),
                    },
                ),
            ).pipe(
                Effect.ensuring(
                    Effect.sync(() => {
                        applyEnv(priorEnv);
                    }),
                ),
            );
            const resolvedFiles = Array.getSomes(edges().map(([url]) => Option.liftThrowable(fileURLToPath)(url)));
            return { id, value: { value: Struct.omit(reply, ['loaded']), loaded: Array.dedupe([...(reply.loaded ?? []), ...resolvedFiles]) } };
        });

        const postFailure = (id: number, error: unknown) => {
            Result.match(
                Result.try(() => channel.postMessage({ id, ok: false, error: toPlainError(error) } satisfies WorkerResponse)),
                {
                    onSuccess: Function.constVoid,
                    onFailure: () => {
                        process.exitCode = 1;
                    },
                },
            );
        };

        channel.on('message', (message: unknown) => {
            const fallbackId = Predicate.hasProperty(message, 'id') && Predicate.isNumber(message.id) ? message.id : 0;
            Effect.runCallback(runRequest(message), {
                onExit: Exit.match({
                    onSuccess: ({ id, value }) => {
                        Result.match(
                            Result.try(() => channel.postMessage({ id, ok: true, value } satisfies WorkerResponse)),
                            {
                                onSuccess: Function.constVoid,
                                onFailure: (error) => postFailure(id, error),
                            },
                        );
                    },
                    onFailure: (cause) => {
                        const [first] = Cause.prettyErrors(cause);
                        postFailure(fallbackId, first ?? new Error(Cause.pretty(cause)));
                    },
                }),
            });
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
