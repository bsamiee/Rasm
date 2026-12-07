import { existsSync, realpathSync } from 'node:fs';
import { registerHooks } from 'node:module';
import { availableParallelism } from 'node:os';
import { isAbsolute, join, posix, sep } from 'node:path';
import process, { env } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { isMainThread, parentPort, Worker } from 'node:worker_threads';
import { readJsonFile } from '@nx/devkit';
import type { PackageJson } from '@nx/devkit/internal';
import type { RawTsconfigJsonCache, walkTsconfigExtendsChain } from '@nx/js/internal';
import { Array, Cause, Effect, Exit, Formatter, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { findImports } from 'nx/src/native';
import type { getRootTsConfigFileName } from 'nx/src/plugins/js/utils/typescript';
import { paths } from '#/paths';

// --- [TYPES] ---------------------------------------------------------------------------

type ModuleEdge = readonly [url: string, specifier: string];

type WorkerEvaluator<Task = unknown, Reply extends object = object> = (task: Task, edges: () => readonly ModuleEdge[]) => Reply | Promise<Reply> | Effect.Effect<Reply, Error>;

interface LoadedWorkerModule {
    readonly evaluate?: WorkerEvaluator<Readonly<Record<string, unknown>>, Record<string, unknown> & { readonly loaded?: readonly string[] }>;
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

const MAX_WORKERS = Math.max(2, Math.min(8, Math.ceil(availableParallelism() / 2)));
const MAX_REUSABLE_PER_MODULE = Math.max(1, Math.min(3, Math.floor(MAX_WORKERS / 2)));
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

let configInputTools: Promise<ConfigInputTools> | null = null;

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatErrorMessage = (error: unknown): string => {
    if (!Error.isError(error)) {
        return Formatter.format(error);
    }
    if (error.cause === undefined) {
        return error.message;
    }
    const nested = formatErrorMessage(error.cause);
    return error.message.includes(nested) ? error.message : `${error.message}: ${nested}`;
};

const toPlainError = (error: unknown): Error => {
    const plain = new Error(formatErrorMessage(error));
    if (Error.isError(error)) {
        plain.name = error.name;
        if (error.stack !== undefined) {
            plain.stack = error.stack;
        }
    }
    return plain;
};

const applyEnv = (target: Readonly<Record<string, string | undefined>>) => {
    Object.keys(env).forEach((key) => {
        if (!(key in target) || target[key] === undefined) {
            Reflect.deleteProperty(env, key);
        }
    });
    Record.toEntries(target).forEach(([key, value]) => {
        if (value !== undefined) {
            Reflect.set(env, key, value);
        }
    });
};

const canStart = (job: PendingJob): boolean => job.fresh || (pool.reusableByModule.get(job.request.module) ?? 0) < MAX_REUSABLE_PER_MODULE;

const markBusy = (job: PendingJob) => {
    if (!job.fresh) {
        pool.reusableByModule.set(job.request.module, (pool.reusableByModule.get(job.request.module) ?? 0) + 1);
    }
};

const unmarkBusy = (job: PendingJob) => {
    if (!job.fresh) {
        const remaining = (pool.reusableByModule.get(job.request.module) ?? 0) - 1;
        if (remaining > 0) {
            pool.reusableByModule.set(job.request.module, remaining);
        } else {
            pool.reusableByModule.delete(job.request.module);
        }
    }
};

const takeIdle = (module: string): IdleWorker | undefined => {
    const preferred = pool.idle.findLastIndex((entry) => entry.lastModule === module);
    return preferred === -1 ? pool.idle.pop() : pool.idle.splice(preferred, 1)[0];
};

const parkWorker = (worker: Worker, lastModule: string) => {
    const onIdleEnd = () => {
        entry.detach();
        const index = pool.idle.indexOf(entry);
        if (index !== -1) {
            pool.idle.splice(index, 1);
            pool.active = Math.max(0, pool.active - 1);
            drainQueue();
        }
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

const drainQueue = () => {
    let progress = true;
    while (progress) {
        progress = false;
        const index = pool.queue.findIndex(canStart);
        if (index === -1) {
            return;
        }
        const job = pool.queue[index];
        if (job === undefined) {
            return;
        }
        const reused = job.fresh ? undefined : takeIdle(job.request.module);
        if (reused !== undefined) {
            pool.queue.splice(index, 1);
            reused.detach();
            dispatchJob(reused.worker, job);
            progress = true;
        } else if (pool.active < MAX_WORKERS) {
            pool.queue.splice(index, 1);
            pool.active += 1;
            dispatchJob(new Worker(new URL(import.meta.url)), job);
            progress = true;
        } else if (job.fresh) {
            const evicted = pool.idle.pop();
            if (evicted !== undefined) {
                pool.queue.splice(index, 1);
                evictIdle(evicted);
                dispatchJob(new Worker(new URL(import.meta.url)), job);
                progress = true;
            }
        }
    }
};

const dispatchJob = (worker: Worker, job: PendingJob) => {
    markBusy(job);
    worker.ref();
    const cleanup = () => {
        worker.off('message', onMessage);
        worker.off('error', onCrash);
        worker.off('exit', onCrash);
    };
    const onMessage = (message: WorkerResponse) => {
        if (message.id !== job.request.id) {
            return;
        }
        cleanup();
        unmarkBusy(job);
        if (job.fresh) {
            pool.active = Math.max(0, pool.active - 1);
            worker.terminate().catch(() => null);
            drainQueue();
        } else {
            const sameModule = pool.queue.findIndex((entry) => !entry.fresh && entry.request.module === job.request.module && canStart(entry));
            const anyReusable = sameModule === -1 ? pool.queue.findIndex((entry) => !entry.fresh && canStart(entry)) : sameModule;
            const next = anyReusable === -1 ? undefined : pool.queue.splice(anyReusable, 1)[0];
            if (next === undefined) {
                parkWorker(worker, job.request.module);
                drainQueue();
            } else {
                dispatchJob(worker, next);
            }
        }
        if (message.ok) {
            job.resolve(message.value);
        } else {
            job.reject(message.error);
        }
    };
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

const enqueue = (module: string, task: Readonly<Record<string, unknown>>, fresh = false) =>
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
            if (index !== -1) {
                pool.queue.splice(index, 1);
            }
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

const loadConfigInputTools = (): Promise<ConfigInputTools> => {
    configInputTools ??= Promise.all([import('@nx/js/internal'), import('nx/src/plugins/js/utils/typescript')]).then(([{ walkTsconfigExtendsChain }, { getRootTsConfigFileName }]) => ({
        walkTsconfigExtendsChain,
        getRootTsConfigFileName,
    }));
    return configInputTools;
};

const configInputs = Effect.fnUntraced(function* ({ workspaceRoot, root, input, loaded, packages, folders = [root], codegen = DEFAULT_CODEGEN, jsonCache = new Map() }: ConfigInputsOptions) {
    const { walkTsconfigExtendsChain, getRootTsConfigFileName } = yield* Effect.tryPromise({
        try: loadConfigInputTools,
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

const evaluateTask = Effect.fnUntraced(function* <S extends Schema.Decoder<object>>(workerModule: string, workspaceRoot: string, file: string, replySchema: S, task: Readonly<Record<string, unknown>> = {}, options?: { readonly fresh?: boolean }) {
    const raw = yield* enqueue(workerModule, { entry: join(workspaceRoot, file), workspaceRoot, ...task }, options?.fresh === true);
    const envelope = yield* Schema.decodeUnknownEffect(Envelope)(raw);
    const decoded = yield* Schema.decodeUnknownEffect(replySchema)(envelope.value);
    return {
        ...decoded,
        loaded: Array.dedupe([file, ...envelope.loaded.map((at) => paths.relativize(workspaceRoot, at))]).filter(paths.isWorkspacePath),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const evaluate = Object.assign(evaluateTask, { configInputs, findPackages, isContained: paths.isContained, once: runOnce });

if (!isMainThread && parentPort !== null) {
    const port = parentPort;
    const staticGraph = new Map<string, Map<string, string>>();
    let activeEdges: ModuleEdge[] = [];

    registerHooks({
        resolve: (specifier, context, nextResolve) => {
            const resolved = nextResolve(specifier, context);
            activeEdges.push([resolved.url, specifier]);
            if (context.parentURL !== undefined && !specifier.startsWith('file://') && !isAbsolute(specifier)) {
                staticGraph.getOrInsertComputed(context.parentURL, () => new Map()).set(resolved.url, specifier);
            }
            return resolved;
        },
    });

    const collectEdges = (entryPath: unknown): readonly ModuleEdge[] => {
        const seen = new Set<string>();
        const collected: ModuleEdge[] = [];
        const queue: string[] = [];
        const addEdge = (url: string, specifier: string) => {
            if (!seen.has(url)) {
                seen.add(url);
                collected.push([url, specifier]);
                queue.push(url);
            }
        };
        if (Predicate.isString(entryPath)) {
            const entryUrl = pathToFileURL(entryPath).href;
            seen.add(entryUrl);
            queue.push(entryUrl);
        }
        activeEdges.forEach(([url, specifier]) => addEdge(url, specifier));
        for (const current of queue) {
            staticGraph.get(current)?.forEach((specifier, targetUrl) => addEdge(targetUrl, specifier));
        }
        return collected;
    };

    const runRequest = Effect.fnUntraced(function* (raw: unknown) {
        const { id, module, task, env: requestEnv } = yield* Schema.decodeUnknownEffect(WorkerRequest)(raw);
        const loaded = yield* Effect.tryPromise({
            try: (): Promise<LoadedWorkerModule> => import(pathToFileURL(module).href),
            catch: (cause) => new Cause.UnknownError(cause, `Failed to import worker module ${module}`),
        });
        const evaluator = loaded.evaluate;
        if (!Predicate.isFunction(evaluator)) {
            return yield* new Cause.IllegalArgumentError(`${module} exports no evaluator function`);
        }
        const priorEnv = { ...env };
        applyEnv(requestEnv);
        activeEdges = [];
        const edges = () => collectEdges(task['entry']);
        const label = Predicate.isString(task['entry']) ? task['entry'] : module;
        const failed = (cause: unknown) => new Cause.UnknownError(cause, `Worker evaluation failed for ${label}`);
        const reply = yield* Effect.suspend(() => {
            try {
                const outcome = evaluator(task, edges);
                return Effect.isEffect(outcome) ? Effect.mapError(outcome, failed) : Effect.tryPromise({ try: () => Promise.resolve(outcome), catch: failed });
            } catch (error) {
                return Effect.fail(failed(error));
            }
        }).pipe(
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
        try {
            port.postMessage({ id, ok: false, error: toPlainError(error) } satisfies WorkerResponse);
        } catch {
            process.exitCode = 1;
        }
    };

    port.on('message', (message: unknown) => {
        const fallbackId = Predicate.hasProperty(message, 'id') && Predicate.isNumber(message.id) ? message.id : 0;
        Effect.runCallback(runRequest(message), {
            onExit: (exit) => {
                if (Exit.isSuccess(exit)) {
                    try {
                        port.postMessage({ id: exit.value.id, ok: true, value: exit.value.value } satisfies WorkerResponse);
                    } catch (error) {
                        postFailure(exit.value.id, error);
                    }
                    return;
                }
                const [first] = Cause.prettyErrors(exit.cause);
                postFailure(fallbackId, first ?? new Error(Cause.pretty(exit.cause)));
            },
        });
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { evaluate };
