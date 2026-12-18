import { existsSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import process from 'node:process';
import { getOutputsForTargetAndConfiguration, readCachedProjectGraph, readJsonFile, workspaceRoot } from '@nx/devkit';
import { type BrowserContext, type CDPSession, chromium, type ConsoleMessage, expect, type Frame, type Page, test, type WebError, type Worker } from '@playwright/test';
import { Array, Cause, Chunk, Deferred, Duration, Effect, Equal, Exit, FiberSet, Formatter, Function, Match, MutableRef, Option, Predicate, Record, Result, Schema, Scope, ScopedCache, UndefinedOr } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_TIMEOUT = Duration.seconds(10);

// --- [MODELS] --------------------------------------------------------------------------

class Unpacked extends Schema.Opaque<Unpacked>()(Schema.StructWithRest(Schema.Struct({ manifest_version: Schema.Literal(3), name: Schema.NonEmptyString, version: Schema.NonEmptyString, default_locale: Schema.optionalKey(Schema.NonEmptyString) }), [Schema.Record(Schema.String, Schema.Unknown)])) {}

class MessageItem extends Schema.Opaque<MessageItem>()(Schema.Struct({ kind: Schema.Literals(['connect', 'disconnect', 'port-in', 'port-out', 'runtime-in', 'runtime-out']), channel: Schema.String, payload: Schema.Unknown })) {}

const decodeNamed = Schema.decodeUnknownEffect(Schema.Struct({ name: Schema.String }));
const decodeUnpacked = Schema.decodeOption(Schema.fromJsonString(Unpacked));
const decodeTargetMessage = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Struct({ id: Schema.optionalKey(Schema.Finite), method: Schema.optionalKey(Schema.String), params: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) })));
const decodeAttachedTarget = Schema.decodeUnknownOption(Schema.Struct({ targetInfo: Schema.Struct({ targetId: Schema.String }) }));
const decodeMessageItem = Schema.decodeUnknownEffect(MessageItem);
const decodeMessageList = Schema.decodeUnknownEffect(Schema.Array(MessageItem));
const decodeStorageRecord = Schema.decodeUnknownEffect(Schema.Record(Schema.String, Schema.Unknown));

// --- [SERVICES] ------------------------------------------------------------------------

class ServiceWorkers {
    readonly #session: CDPSession;
    readonly #versions = new Map<string, { readonly versionId: string; readonly scriptURL: string; readonly runningStatus: string }>();
    readonly #errors = MutableRef.make(Chunk.empty<string>());

    private constructor(session: CDPSession) {
        this.#session = session;
        session.on('ServiceWorker.workerVersionUpdated', ({ versions }) => {
            versions.forEach((version) => {
                this.#versions.set(version.versionId, version);
            });
        });
        session.on('ServiceWorker.workerErrorReported', ({ errorMessage }) => {
            MutableRef.update(this.#errors, Chunk.append(`service worker error: ${errorMessage.errorMessage}`));
        });
    }

    get errors(): readonly string[] {
        return this.#errors.pipe(MutableRef.get, Chunk.toReadonlyArray);
    }

    static observe(session: CDPSession) {
        return Effect.sync(() => new ServiceWorkers(session)).pipe(Effect.tap(() => Effect.promise(() => session.send('ServiceWorker.enable'))));
    }

    start(scope: string) {
        return Effect.promise(() => this.#session.send('ServiceWorker.startWorker', { scopeURL: scope }));
    }

    stop(scope: string) {
        return Effect.suspend(() => Effect.forEach(this.#under(scope), ({ versionId }) => Effect.promise(() => this.#session.send('ServiceWorker.stopWorker', { versionId })), { concurrency: 'unbounded', discard: true })).pipe(Effect.andThen(this.stopped(scope)));
    }

    stopped(scope: string) {
        const idle = () => this.#under(scope).every(({ runningStatus }) => runningStatus === 'stopped');
        return Effect.suspend(() =>
            idle()
                ? Effect.void
                : Effect.callback<void>((resume) => {
                      const onUpdated = (): void => {
                          if (idle()) {
                              this.#session.off('ServiceWorker.workerVersionUpdated', onUpdated);
                              resume(Effect.void);
                          }
                      };
                      this.#session.on('ServiceWorker.workerVersionUpdated', onUpdated);
                      return Effect.sync(() => this.#session.off('ServiceWorker.workerVersionUpdated', onUpdated));
                  }),
        ).pipe(Effect.timeoutOrElse({ duration: DEFAULT_TIMEOUT, orElse: () => Effect.fail(new Cause.TimeoutError(`Service workers under ${scope} did not stop within ${Duration.format(DEFAULT_TIMEOUT)}`)) }));
    }

    #under(scope: string) {
        return this.#versions
            .values()
            .filter(({ scriptURL }) => scriptURL.startsWith(scope))
            .toArray();
    }
}

class Extension {
    // --- [LIFECYCLE]

    readonly #worker: MutableRef.MutableRef<Worker>;
    readonly #id: string;
    readonly #root: string;
    readonly #folder: string;
    readonly #context: BrowserContext;
    readonly #browser: CDPSession;
    readonly #serviceWorkers: ServiceWorkers;
    readonly #scope: Scope.Closeable;
    readonly #runFork: Effect.Success<ReturnType<typeof FiberSet.makeRuntime<never>>>;
    readonly #sessions: ScopedCache.ScopedCache<Page | Frame, CDPSession>;
    readonly #transparency = new Map<Page, boolean>();
    readonly #waiterId = MutableRef.make(1);

    readonly storage = {
        get: (area: 'sync' | 'local' | 'session', keys?: string | readonly string[] | null) =>
            this.#swEval((live) => live.evaluate(({ target, query }) => (query === undefined ? browser.storage[target].get() : browser.storage[target].get(query)), { target: area, query: typeof keys === 'string' || keys === null || keys === undefined ? keys : [...keys] })).pipe(
                Effect.flatMap(decodeStorageRecord),
                Effect.runPromise,
            ),
        set: (area: 'sync' | 'local' | 'session', items: Record.ReadonlyRecord<string, unknown>) => this.#swEval((live) => live.evaluate(({ target, data }) => browser.storage[target].set(data), { target: area, data: items })).pipe(Effect.asVoid, Effect.runPromise),
        remove: (area: 'sync' | 'local' | 'session', keys: string | readonly string[]) => this.#swEval((live) => live.evaluate(({ target, query }) => browser.storage[target].remove(query), { target: area, query: typeof keys === 'string' ? keys : [...keys] })).pipe(Effect.asVoid, Effect.runPromise),
        clear: (area: 'sync' | 'local' | 'session') => this.#swEval((live) => live.evaluate((target) => browser.storage[target].clear(), area)).pipe(Effect.asVoid, Effect.runPromise),
    };

    readonly messages = {
        watch: () => Effect.flatMap(this.#liveWorker(), Extension.#installMessageTap).pipe(Effect.runPromise),
        list: () => this.#tappedEval((live) => live.evaluate("globalThis[Symbol.for('@rasm/testing/messages')].list()")).pipe(Effect.flatMap(decodeMessageList), Effect.runPromise),
        clear: () => this.#tappedEval((live) => live.evaluate("globalThis[Symbol.for('@rasm/testing/messages')].clear()")).pipe(Effect.asVoid, Effect.runPromise),
        waitFor: (filter: { readonly kind?: MessageItem['kind']; readonly channel?: string; readonly tag?: string } = {}, { timeout = DEFAULT_TIMEOUT }: { readonly timeout?: Duration.Input } = {}) =>
            Effect.gen({ self: this }, function* () {
                const live = yield* this.#liveWorker();
                yield* Extension.#installMessageTap(live);
                const id = MutableRef.get(this.#waiterId);
                MutableRef.set(this.#waiterId, id + 1);
                const limit = Option.getOrElse(Duration.fromInput(timeout), () => DEFAULT_TIMEOUT);
                const raw: unknown = yield* Effect.promise(() =>
                    live.evaluate(
                        ({ wanted, waiterId }) => {
                            const tap: unknown = Reflect.get(globalThis, Symbol.for('@rasm/testing/messages'));
                            return typeof tap === 'object' && tap !== null && 'wait' in tap && typeof tap.wait === 'function' ? Promise.resolve(Reflect.apply(tap.wait, tap, [wanted, waiterId])) : Promise.reject(new TypeError('Message observer is not installed'));
                        },
                        { wanted: filter, waiterId: id },
                    ),
                ).pipe(
                    Effect.onInterrupt(() =>
                        Effect.ignoreCause(
                            Effect.promise(() =>
                                live.evaluate((waiterId) => {
                                    const tap: unknown = Reflect.get(globalThis, Symbol.for('@rasm/testing/messages'));
                                    const cancel: unknown = typeof tap === 'object' && tap !== null ? Reflect.get(tap, 'cancel') : undefined;
                                    const result: unknown = typeof cancel === 'function' ? Reflect.apply(cancel, tap, [waiterId]) : undefined;
                                    return result;
                                }, id),
                            ),
                        ),
                    ),
                    Effect.timeoutOrElse({ duration: limit, orElse: () => Effect.fail(new Cause.TimeoutError(`No matching extension message arrived within ${Duration.format(limit)}`)) }),
                );
                return yield* decodeMessageItem(raw);
            }).pipe(Effect.runPromise),
    };

    private constructor(params: {
        readonly worker: Worker;
        readonly folder: string;
        readonly context: BrowserContext;
        readonly browser: CDPSession;
        readonly serviceWorkers: ServiceWorkers;
        readonly scope: Scope.Closeable;
        readonly runFork: Effect.Success<ReturnType<typeof FiberSet.makeRuntime<never>>>;
        readonly sessions: ScopedCache.ScopedCache<Page | Frame, CDPSession>;
    }) {
        this.#worker = MutableRef.make(params.worker);
        this.#id = new URL(params.worker.url()).host;
        this.#root = new URL('/', params.worker.url()).href;
        this.#folder = params.folder;
        this.#context = params.context;
        this.#browser = params.browser;
        this.#serviceWorkers = params.serviceWorkers;
        this.#scope = params.scope;
        this.#runFork = params.runFork;
        this.#sessions = params.sessions;
    }

    get worker(): Worker {
        return MutableRef.get(this.#worker);
    }

    get id(): string {
        return this.#id;
    }

    liveWorker(): Promise<Worker> {
        return this.#liveWorker().pipe(Effect.runPromise);
    }

    static readonly test = test.extend<{ readonly extension: Extension; readonly zeroErrors: void }, { readonly built: { readonly folder: string; readonly root: string; readonly manifest: Unpacked }; readonly launched: BrowserContext }>({
        built: [
            ({}, use, { config: { configFile } }) =>
                Effect.gen(function* () {
                    const { name } = yield* Effect.flatMap(Effect.fromNullishOr(configFile), (file) => decodeNamed(readJsonFile(join(dirname(file), 'package.json'))));
                    const graph = readCachedProjectGraph();
                    const nodes = Array.filterMap(graph.dependencies[name] ?? [], ({ target }) => Result.fromOption(Option.fromNullishOr(graph.nodes[target]), Function.constVoid));
                    const outputs = nodes.flatMap((node) =>
                        Record.keys(Record.filter(node.data.targets ?? {}, (target) => target.outputs !== undefined)).flatMap((target) => getOutputsForTargetAndConfiguration({ project: node.name, target }, {}, node).map((at) => ({ folder: join(workspaceRoot, at), root: join(workspaceRoot, node.data.root) }))),
                    );
                    const builds = Array.filterMap(
                        Array.dedupeWith(outputs, (one, other) => one.folder === other.folder),
                        (output) =>
                            Result.fromOption(
                                Option.liftPredicate(join(output.folder, 'manifest.json'), existsSync).pipe(
                                    Option.flatMap((file) => decodeUnpacked(readFileSync(file, 'utf-8'))),
                                    Option.map((manifest) => ({ ...output, manifest })),
                                ),
                                Function.constVoid,
                            ),
                    );
                    const built = yield* (builds.length === 1 ? Array.head(builds) : Option.none()).pipe(Effect.fromOption(() => new Cause.UnknownError(builds, `${name} reads ${builds.length} unpacked Manifest V3 extensions from the outputs its dependencies declare, and a suite loads exactly one`)));
                    yield* Effect.promise(() => use(built));
                }).pipe(Effect.runPromise),
            { scope: 'worker' },
        ],
        launched: [
            ({ headless, launchOptions }, use, { project }) =>
                Effect.gen(function* () {
                    const { viewport, deviceScaleFactor, colorScheme, locale, timezoneId, contextOptions } = project.use;
                    const stated = Record.filter({ viewport, deviceScaleFactor, colorScheme, locale, timezoneId }, Predicate.isNotUndefined);
                    const args = Array.dedupe([
                        '--enable-unsafe-extension-debugging',
                        ...(launchOptions.args ?? []),
                        ...Option.fromUndefinedOr(deviceScaleFactor).pipe(
                            Option.map((factor) => `--force-device-scale-factor=${factor}`),
                            Option.toArray,
                        ),
                    ]);
                    yield* Effect.acquireRelease(
                        Effect.sync(() => {
                            const previous = process.env['PW_CHROMIUM_ATTACH_TO_OTHER'];
                            process.env['PW_CHROMIUM_ATTACH_TO_OTHER'] = '1';
                            return previous;
                        }),
                        (previous) =>
                            Effect.sync(() =>
                                UndefinedOr.match(previous, {
                                    onUndefined: () => {
                                        Reflect.deleteProperty(process.env, 'PW_CHROMIUM_ATTACH_TO_OTHER');
                                    },
                                    onDefined: (prior) => {
                                        process.env['PW_CHROMIUM_ATTACH_TO_OTHER'] = prior;
                                    },
                                }),
                            ),
                    );
                    const context = yield* Effect.acquireDisposable(Effect.promise(() => chromium.launchPersistentContext('', { ...launchOptions, args, ...stated, ...contextOptions, headless, channel: 'chromium', ignoreDefaultArgs: ['--disable-extensions'] })));
                    yield* Effect.promise(() => use(context));
                }).pipe(Effect.scoped, Effect.runPromise),
            { scope: 'worker' },
        ],
        context: ({ launched }, use) =>
            Effect.gen(function* () {
                const open = new Set(launched.pages());
                yield* Effect.addFinalizer(() => Effect.promise(() => launched.unrouteAll({ behavior: 'ignoreErrors' })));
                yield* Effect.addFinalizer(() => Effect.forEach(new Set(launched.pages()).difference(open), (page) => Effect.ignoreCause(Effect.promise(() => page.close())), { discard: true }));
                yield* Effect.promise(() => use(launched));
            }).pipe(Effect.scoped, Effect.runPromise),
        extension: ({ context, built: { folder } }, use) =>
            Effect.gen(function* () {
                const browser = yield* Effect.acquireRelease(
                    Effect.flatMap(Effect.fromNullishOr(context.browser()), (held) => Effect.promise(() => held.newBrowserCDPSession())),
                    (session) => Effect.ignoreCause(Effect.promise(() => session.detach())),
                );
                const serviceWorkers = yield* Array.head(context.pages()).pipe(
                    Effect.fromOption(() => new Cause.UnknownError(context, 'The launched browser holds no page whose session reports service worker versions')),
                    Effect.flatMap((anchor) => Extension.#cdp(context, anchor)),
                    Effect.flatMap(ServiceWorkers.observe),
                );
                const [worker] = yield* Effect.acquireRelease(Extension.#load(context, browser, { path: folder }), ([loaded, { id }]) =>
                    Effect.tryPromise({ try: () => browser.send('Extensions.uninstall', { id }), catch: Function.constVoid }).pipe(Effect.andThen(Effect.orDie(serviceWorkers.stopped(new URL('/', loaded.url()).href))), Effect.ignore),
                );
                yield* Extension.#activated(worker);
                const scope = yield* Effect.flatMap(Effect.scope, Scope.fork);
                const [sessions, runFork] = yield* Effect.all([ScopedCache.make({ lookup: (target: Page | Frame) => Extension.#cdp(context, target), capacity: Number.POSITIVE_INFINITY }), FiberSet.makeRuntime<never>()]).pipe(Scope.provide(scope));
                yield* Effect.promise(() => use(new Extension({ worker, folder, context, browser, serviceWorkers, scope, runFork, sessions })));
            }).pipe(Effect.scoped, Effect.runPromise),
        zeroErrors: [
            ({ context, extension }, use) =>
                Effect.gen(function* () {
                    const captured = MutableRef.make(Chunk.empty<string>());
                    const onWebError = (error: WebError) => {
                        MutableRef.update(captured, Chunk.append(`pageerror (${error.page()?.url() ?? 'unknown'}): ${error.error().message}`));
                    };
                    const onConsole = (message: ConsoleMessage) => {
                        if (message.type() === 'error') {
                            MutableRef.update(captured, Chunk.append(`console.error: ${message.text()}`));
                        }
                    };
                    yield* Effect.acquireUseRelease(
                        Effect.sync(() => {
                            context.on('weberror', onWebError);
                            context.on('console', onConsole);
                        }),
                        () => Effect.promise(() => use()),
                        () =>
                            Effect.sync(() => {
                                context.off('weberror', onWebError);
                                context.off('console', onConsole);
                            }),
                    );
                    expect(Array.dedupe([...captured.pipe(MutableRef.get, Chunk.toReadonlyArray), ...extension.#serviceWorkers.errors]), 'unexpected uncaught pageerror, console.error, or service worker runtime error').toStrictEqual([]);
                }).pipe(Effect.scoped, Effect.runPromise),
            { auto: true },
        ],
    });

    static #load(context: BrowserContext, browser: CDPSession, unpacked: { readonly path: string; readonly enableInIncognito?: boolean }) {
        return Effect.promise((signal) => {
            const loading = browser.send('Extensions.loadUnpacked', unpacked);
            return Promise.all([context.waitForEvent('serviceworker', { predicate: (candidate) => loading.then(({ id }) => new URL(candidate.url()).host === id), signal }), loading]);
        });
    }

    // --- [MONITORING]

    static #activated(worker: Worker) {
        return Effect.promise(() =>
            worker.evaluate(() => {
                const scope: object = globalThis;
                const held = 'serviceWorker' in scope && scope.serviceWorker instanceof ServiceWorker ? scope.serviceWorker : undefined;
                const { promise, resolve, reject } = Promise.withResolvers<void>();
                const outcomes = new Map<ServiceWorkerState | undefined, () => void>([
                    [undefined, () => reject(new TypeError('No service worker runs this script'))],
                    ['activated', resolve],
                    ['redundant', () => reject(new TypeError('The service worker is redundant and never activates'))],
                ]);
                const listening = new AbortController();
                held?.addEventListener('statechange', () => outcomes.get(held.state)?.(), { signal: listening.signal });
                outcomes.get(held?.state)?.();
                return promise.finally(() => listening.abort());
            }),
        );
    }

    static #installMessageTap(live: Worker) {
        return Effect.promise(() =>
            live.evaluate(() => {
                const key = Symbol.for('@rasm/testing/messages');
                if (!(key in globalThis)) {
                    const events = new Map<number, { readonly kind: string; readonly channel: string; readonly payload: unknown }>();
                    const consumed = new Set<number>();
                    const waiters = new Map<number, { readonly matches: (entry: { readonly kind: string; readonly channel: string; readonly payload: unknown }) => boolean; readonly resolve: (entry: unknown) => void; readonly reject: (reason: DOMException) => void }>();
                    const summarize = (value: unknown): unknown => {
                        const pick = [
                            value instanceof Blob ? () => ({ _blob: true, type: value.type, size: value.size }) : undefined,
                            value instanceof ArrayBuffer || ArrayBuffer.isView(value) ? () => ({ _bytes: value.byteLength }) : undefined,
                            globalThis.Array.isArray(value) ? () => value.map(summarize) : undefined,
                            typeof value === 'object' && value !== null ? (): unknown => Object.assign({}, ...Reflect.ownKeys(value).flatMap((prop) => (typeof prop === 'string' ? [{ [prop]: summarize(Reflect.get(value, prop)) }] : []))) : undefined,
                        ].find((build) => build !== undefined);
                        return pick === undefined ? value : pick();
                    };
                    const record = (kind: string, channel: string, payload: unknown) => {
                        const index = events.size;
                        const entry = { kind, channel, payload: summarize(payload) };
                        events.set(index, entry);
                        waiters
                            .entries()
                            .filter(([, waiter]) => waiter.matches(entry))
                            .take(1)
                            .forEach(([id, waiter]) => {
                                consumed.add(index);
                                waiters.delete(id);
                                waiter.resolve(entry);
                            });
                    };
                    const observePort = (port: chrome.runtime.Port) => {
                        record('connect', port.name, null);
                        port.onMessage.addListener((payload: unknown) => record('port-in', port.name, payload));
                        port.onDisconnect.addListener(() => record('disconnect', port.name, null));
                        const post = port.postMessage.bind(port);
                        Reflect.set(port, 'postMessage', (payload: unknown) => {
                            record('port-out', port.name, payload);
                            post(payload);
                        });
                    };
                    browser.runtime.onConnect.addListener(observePort);
                    browser.runtime.onMessage.addListener((payload: unknown) => record('runtime-in', 'runtime', payload));
                    const connectTab = browser.tabs.connect.bind(browser.tabs);
                    Reflect.set(browser.tabs, 'connect', (tabId: number, info?: chrome.tabs.ConnectInfo) => {
                        const port = connectTab(tabId, info);
                        observePort(port);
                        return port;
                    });
                    const sendTab = browser.tabs.sendMessage.bind(browser.tabs);
                    Reflect.set(browser.tabs, 'sendMessage', (tabId: number, message: unknown, options?: chrome.tabs.MessageSendOptions) => {
                        record('runtime-out', `tab:${tabId}`, message);
                        return options === undefined ? sendTab(tabId, message) : sendTab(tabId, message, options);
                    });
                    const sendRuntime = browser.runtime.sendMessage.bind(browser.runtime);
                    Reflect.set(browser.runtime, 'sendMessage', (...args: readonly unknown[]) => {
                        const [first, second] = args;
                        const directed = typeof first === 'string' && args.length >= 2;
                        record('runtime-out', directed ? first : 'runtime', directed ? second : first);
                        const result: unknown = Reflect.apply(sendRuntime, browser.runtime, args);
                        return result;
                    });
                    Reflect.set(globalThis, key, {
                        list: () => globalThis.Array.from(events.values()),
                        clear: () => {
                            events.clear();
                            consumed.clear();
                        },
                        cancel: (id: number) => {
                            const waiter = waiters.get(id);
                            waiters.delete(id);
                            waiter?.reject(new DOMException('Message wait cancelled', 'AbortError'));
                        },
                        wait: (wanted: { readonly kind?: string; readonly channel?: string; readonly tag?: string }, id: number) => {
                            const matches = (entry: { readonly kind: string; readonly channel: string; readonly payload: unknown }) =>
                                (wanted.kind === undefined || entry.kind === wanted.kind) && (wanted.channel === undefined || entry.channel === wanted.channel) && (wanted.tag === undefined || (typeof entry.payload === 'object' && entry.payload !== null && '_tag' in entry.payload && entry.payload._tag === wanted.tag));
                            const { promise, resolve, reject } = Promise.withResolvers<unknown>();
                            waiters.set(id, { matches, resolve, reject });
                            events
                                .entries()
                                .filter(([index, entry]) => !consumed.has(index) && matches(entry))
                                .take(1)
                                .forEach(([index, entry]) => {
                                    consumed.add(index);
                                    waiters.delete(id);
                                    resolve(entry);
                                });
                            return promise;
                        },
                    });
                }
            }),
        );
    }

    // --- [TARGETS]

    #liveWorker() {
        return Effect.map(this.#serviceWorkers.start(this.#root), () => MutableRef.get(this.#worker));
    }

    #swEval<A>(run: (live: Worker) => Promise<A>) {
        return Effect.flatMap(this.#liveWorker(), (live) => Effect.promise(() => run(live)));
    }

    #tappedEval<A>(run: (live: Worker) => Promise<A>) {
        return Effect.flatMap(this.#liveWorker(), (live) => Extension.#installMessageTap(live).pipe(Effect.andThen(Effect.promise(() => run(live)))));
    }

    static #cdp(context: BrowserContext, target: Page | Frame) {
        return Effect.acquireRelease(
            Effect.promise(() => context.newCDPSession(target)),
            (session) => Effect.ignoreCause(Effect.promise(() => session.detach())),
        );
    }

    #windowId(page: Page) {
        return Extension.#cdp(this.#context, page).pipe(
            Effect.flatMap((session) => Effect.promise(() => session.send('Browser.getWindowForTarget'))),
            Effect.map(({ windowId }) => windowId),
        );
    }

    #applyReducedTransparency(target: Page | Frame, enabled: boolean) {
        return ScopedCache.get(this.#sessions, Equal.byReferenceUnsafe(target)).pipe(
            Effect.flatMap((session) => Effect.promise(() => session.send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-reduced-transparency', value: enabled ? 'reduce' : '' }] }))),
            Effect.asVoid,
        );
    }

    #emulatePageTransparency(target: Page, enabled: boolean) {
        return Effect.gen({ self: this }, function* () {
            const apply = (frame: Frame, active: boolean) => Effect.ignoreCause(this.#applyReducedTransparency(frame, active));
            const onFrame = (frame: Frame): void => {
                const active = this.#transparency.get(target);
                if (active !== undefined && frame !== target.mainFrame()) {
                    this.#runFork(apply(frame, active));
                }
            };
            const onDetach = (frame: Frame) => {
                this.#runFork(ScopedCache.invalidate(this.#sessions, Equal.byReferenceUnsafe(frame)));
            };
            yield* Effect.acquireRelease(
                Effect.sync(() => {
                    target.on('frameattached', onFrame);
                    target.on('framenavigated', onFrame);
                    target.on('framedetached', onDetach);
                }),
                () =>
                    Effect.sync(() => {
                        target.off('frameattached', onFrame);
                        target.off('framenavigated', onFrame);
                        target.off('framedetached', onDetach);
                        this.#transparency.delete(target);
                    }),
            ).pipe(Scope.provide(this.#scope), Effect.when(Effect.sync(() => !this.#transparency.has(target))));
            this.#transparency.set(target, enabled);
            yield* this.#applyReducedTransparency(target, enabled);
            yield* Effect.forEach(
                target.frames().filter((frame) => frame !== target.mainFrame()),
                (frame) => apply(frame, enabled),
                { discard: true },
            );
        });
    }

    #tabOwnsPage(tabTargetId: string, pageTargetId: string) {
        return Effect.gen({ self: this }, function* () {
            const { sessionId } = yield* Effect.acquireRelease(
                Effect.promise(() => this.#browser.send('Target.attachToTarget', { targetId: tabTargetId, flatten: false })),
                ({ sessionId: attached }) => Effect.ignoreCause(Effect.promise(() => this.#browser.send('Target.detachFromTarget', { sessionId: attached }))),
            );
            const owns = MutableRef.make(false);
            const settled = yield* Deferred.make<boolean>();
            const onMessage = (event: { readonly sessionId: string; readonly message: string }): void => {
                const parsed = Option.liftPredicate(event, ({ sessionId: id }) => id === sessionId).pipe(Option.flatMap(({ message }) => decodeTargetMessage(message)));
                if (Option.isSome(parsed)) {
                    Match.value(parsed.value).pipe(
                        Match.when({ method: 'Target.attachedToTarget' }, ({ params }) => {
                            MutableRef.update(
                                owns,
                                (known) =>
                                    known ||
                                    Option.fromUndefinedOr(params).pipe(
                                        Option.flatMap(decodeAttachedTarget),
                                        Option.exists(({ targetInfo }) => targetInfo.targetId === pageTargetId),
                                    ),
                            );
                        }),
                        Match.when({ id: 1 }, () => {
                            Deferred.doneUnsafe(settled, owns.pipe(MutableRef.get, Exit.succeed));
                        }),
                        Match.option,
                    );
                }
            };
            this.#browser.on('Target.receivedMessageFromTarget', onMessage);
            yield* Effect.addFinalizer(() => Effect.sync(() => this.#browser.off('Target.receivedMessageFromTarget', onMessage)));
            yield* Effect.promise(() => this.#browser.send('Target.sendMessageToTarget', { sessionId, message: Formatter.formatJson({ id: 1, method: 'Target.setAutoAttach', params: { autoAttach: true, waitForDebuggerOnStart: false, flatten: false } }) }));
            return yield* Deferred.await(settled);
        }).pipe(Effect.scoped);
    }

    #tabbed(page: Page) {
        return Effect.gen({ self: this }, function* () {
            const { targetInfo } = yield* Effect.flatMap(Extension.#cdp(this.#context, page), (session) => Effect.promise(() => session.send('Target.getTargetInfo')));
            const { targetInfos } = yield* Effect.promise(() => this.#browser.send('Target.getTargets', { filter: [{ type: 'tab' }] }));
            const sameContext = targetInfo.browserContextId === undefined ? targetInfos : Array.filter(targetInfos, ({ browserContextId }) => browserContextId === targetInfo.browserContextId);
            const byUrl = Array.filter(sameContext, ({ url }) => url === targetInfo.url);
            return yield* (byUrl.length === 1 ? Array.head(byUrl) : Option.none()).pipe(
                Option.match({
                    onSome: Effect.succeed,
                    onNone: () =>
                        Effect.forEach(byUrl.length > 1 ? byUrl : sameContext, (tab) => this.#tabOwnsPage(tab.targetId, targetInfo.targetId).pipe(Effect.map((owns) => ({ tab, owns })))).pipe(
                            Effect.flatMap((ownership) =>
                                Array.findFirst(ownership, ({ owns }) => owns).pipe(
                                    Option.map(({ tab }) => tab),
                                    Effect.fromOption(() => new Cause.UnknownError(ownership, `No enclosing tab target found for page ${targetInfo.targetId} (${targetInfo.url})`)),
                                ),
                            ),
                        ),
                }),
            );
        });
    }

    #act(page: Page) {
        return Effect.flatMap(this.#tabbed(page), ({ targetId }) => Effect.promise(() => this.#browser.send('Extensions.triggerAction', { id: this.#id, targetId })));
    }

    #dispatchCommand(name: string, page?: Page) {
        return Effect.gen({ self: this }, function* () {
            const live = yield* this.#liveWorker();
            const windowId = yield* Option.fromUndefinedOr(page).pipe(
                Option.map((target) => Effect.promise(() => target.bringToFront()).pipe(Effect.andThen(this.#windowId(target)))),
                Effect.transposeOption,
            );
            const query: chrome.tabs.QueryInfo = Option.match(windowId, { onNone: () => ({ active: true, lastFocusedWindow: true }), onSome: (id) => ({ active: true, windowId: id }) });
            const tab = yield* Effect.promise(() => live.evaluate((info) => browser.tabs.query(info).then(([found]) => found), query));
            yield* Effect.promise(() =>
                live.evaluate(
                    ([command, activeTab]) => {
                        const dispatch: unknown = Reflect.get(browser.commands.onCommand, 'dispatch');
                        return typeof dispatch === 'function' ? Promise.resolve(Reflect.apply(dispatch, browser.commands.onCommand, [command, activeTab])) : Promise.reject(new TypeError('browser.commands.onCommand.dispatch is unavailable'));
                    },
                    [name, tab] as const,
                ),
            );
        });
    }

    // --- [ACTIONS]

    act(page: Page) {
        return this.#act(page).pipe(Effect.asVoid, Effect.scoped, Effect.runPromise);
    }

    command(name: string, page?: Page) {
        return (
            name === '_execute_action'
                ? Option.fromUndefinedOr(page).pipe(
                      Option.orElse(() => Array.head(this.#context.pages())),
                      Effect.fromOption(() => new Cause.UnknownError(name, 'No page open for _execute_action')),
                      Effect.flatMap((target) => this.#act(target)),
                  )
                : this.#dispatchCommand(name, page)
        ).pipe(Effect.asVoid, Effect.scoped, Effect.runPromise);
    }

    popup(page: Page, trigger: () => Promise<unknown> = () => this.act(page)): Promise<Page> {
        return Effect.promise((signal) =>
            Promise.all([
                this.#context.waitForEvent('page', {
                    predicate: (candidate) =>
                        candidate
                            .waitForLoadState('load')
                            .then(() => candidate.url().startsWith(this.#root))
                            .catch(() => false),
                    signal,
                    timeout: 0,
                }),
                trigger(),
            ]),
        ).pipe(
            Effect.map(([opened]) => opened),
            Effect.timeoutOrElse({ duration: DEFAULT_TIMEOUT, orElse: () => Effect.fail(new Cause.TimeoutError(`No popup opened for ${this.#id} on ${page.url()}`)) }),
            Effect.runPromise,
        );
    }

    toolbar(page: Page) {
        return Effect.gen({ self: this }, function* () {
            const windowId = yield* this.#windowId(page);
            const live = yield* this.#liveWorker();
            const tabId = yield* Effect.promise(() => live.evaluate((query) => browser.tabs.query(query).then(([tab]) => tab?.id ?? browser.tabs.TAB_ID_NONE), { active: true, windowId }));
            return yield* Effect.all({ badge: Effect.promise(() => live.evaluate((details) => browser.action.getBadgeText(details), { tabId })), title: Effect.promise(() => live.evaluate((details) => browser.action.getTitle(details), { tabId })) });
        }).pipe(Effect.scoped, Effect.runPromise);
    }

    stop() {
        return this.#serviceWorkers.stop(this.#root).pipe(Effect.runPromise);
    }

    evaluate(page: Page, expression: string) {
        return Effect.gen({ self: this }, function* () {
            const session = yield* Extension.#cdp(this.#context, page);
            const worlds = new Set<{ readonly id: number; readonly origin: string }>();
            const onContext = ({ context }: { readonly context: { readonly id: number; readonly origin: string } }) => {
                worlds.add(context);
            };
            session.on('Runtime.executionContextCreated', onContext);
            yield* Effect.addFinalizer(() => Effect.sync(() => session.off('Runtime.executionContextCreated', onContext)));
            yield* Effect.promise(() => session.send('Runtime.enable'));
            const { id } = yield* Array.findLast(worlds, ({ origin }) => origin === `chrome-extension://${this.#id}`).pipe(Effect.fromOption(() => new Cause.UnknownError(worlds, `${page.url()} holds no isolated world of ${this.#id}, which the extension's first script injection into the page creates`)));
            const { result, exceptionDetails } = yield* Effect.promise(() => session.send('Runtime.evaluate', { contextId: id, expression, returnByValue: true, awaitPromise: true }));
            return yield* UndefinedOr.match(exceptionDetails, { onUndefined: () => Effect.succeed<unknown>(result.value), onDefined: (thrown) => Effect.fail(new Cause.UnknownError(thrown, `${expression} throws in the isolated world of ${this.#id}: ${thrown.text}`)) });
        }).pipe(Effect.scoped, Effect.runPromise);
    }

    emulateReducedTransparency(target: Page | Frame, enabled: boolean) {
        return ('frames' in target ? this.#emulatePageTransparency(target, enabled) : this.#applyReducedTransparency(target, enabled)).pipe(Effect.runPromise);
    }

    reload(options?: { readonly enableInIncognito?: boolean }) {
        return Effect.gen({ self: this }, function* () {
            const [reloaded] = yield* Extension.#load(this.#context, this.#browser, options?.enableInIncognito === undefined ? { path: this.#folder } : { path: this.#folder, enableInIncognito: options.enableInIncognito });
            MutableRef.set(this.#worker, reloaded);
            yield* Extension.#activated(reloaded);
            return reloaded;
        }).pipe(Effect.runPromise);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Extension };
