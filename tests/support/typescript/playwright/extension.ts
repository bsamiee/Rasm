import { existsSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { env } from 'node:process';
import { getOutputsForTargetAndConfiguration, readCachedProjectGraph, readJsonFile, workspaceRoot } from '@nx/devkit';
import { type BrowserContext, type CDPSession, chromium, type ConsoleMessage, expect, type Frame, type Page, test, type WebError, type Worker } from '@playwright/test';
import { Array, Cause, Deferred, Duration, Effect, Exit, Formatter, Function, MutableRef, Option, Predicate, Record, Result, Schedule, Schema, Scope, UndefinedOr } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type StorageArea = 'sync' | 'local' | 'session';

// --- [MODELS] --------------------------------------------------------------------------

const Named = Schema.Struct({ name: Schema.String });
const Unpacked = Schema.fromJsonString(Schema.StructWithRest(Schema.Struct({ manifest_version: Schema.Literal(3), name: Schema.NonEmptyString, version: Schema.NonEmptyString, default_locale: Schema.optionalKey(Schema.NonEmptyString) }), [Schema.Record(Schema.String, Schema.Unknown)]));
const TargetMessage = Schema.fromJsonString(Schema.Struct({ id: Schema.optionalKey(Schema.Finite), method: Schema.optionalKey(Schema.String), params: Schema.optionalKey(Schema.Record(Schema.String, Schema.Unknown)) }));
const AttachedTarget = Schema.Struct({ targetInfo: Schema.Struct({ targetId: Schema.String }) });
const ExceptionEvent = Schema.Struct({ exceptionDetails: Schema.Struct({ text: Schema.String, exception: Schema.optionalKey(Schema.Struct({ description: Schema.optionalKey(Schema.String) })) }) });
class MessageItem extends Schema.Opaque<MessageItem>()(Schema.Struct({ kind: Schema.Literals(['connect', 'disconnect', 'port-in', 'port-out', 'runtime-in', 'runtime-out']), channel: Schema.String, payload: Schema.Unknown })) {}
const MessageList = Schema.Array(MessageItem);
const StorageRecord = Schema.Record(Schema.String, Schema.Unknown);

const decodeTargetMessage = Schema.decodeUnknownOption(TargetMessage);
const decodeAttachedTarget = Schema.decodeUnknownOption(AttachedTarget);
const decodeExceptionEvent = Schema.decodeUnknownOption(ExceptionEvent);

// --- [SERVICES] ------------------------------------------------------------------------

class Extension {
    // --- [LIFECYCLE]

    readonly #worker: MutableRef.MutableRef<Worker>;
    readonly #id: string;
    readonly #folder: string;
    readonly #context: BrowserContext;
    readonly #browser: CDPSession;
    readonly #scope: Scope.Closeable;
    readonly #sessions = new Map<Page | Frame, CDPSession>();
    readonly #transparency = new Map<Page, boolean>();
    readonly #detachWorker = MutableRef.make<Effect.Effect<void>>(Effect.void);
    readonly #errors: string[] = [];
    readonly #waiterId = MutableRef.make(1);

    readonly storage = {
        get: (area: StorageArea, keys?: string | readonly string[] | null) =>
            this.#swEval((live) => live.evaluate(({ target, query }) => (query === undefined ? browser.storage[target].get() : browser.storage[target].get(query)), { target: area, query: typeof keys === 'string' || keys === null || keys === undefined ? keys : [...keys] })).pipe(
                Effect.flatMap(Schema.decodeUnknownEffect(StorageRecord)),
                Effect.scoped,
                Effect.runPromise,
            ),
        set: (area: StorageArea, items: Record.ReadonlyRecord<string, unknown>) => this.#swEval((live) => live.evaluate(({ target, data }) => browser.storage[target].set(data), { target: area, data: items })).pipe(Effect.asVoid, Effect.scoped, Effect.runPromise),
        remove: (area: StorageArea, keys: string | readonly string[]) => this.#swEval((live) => live.evaluate(({ target, query }) => browser.storage[target].remove(query), { target: area, query: typeof keys === 'string' ? keys : [...keys] })).pipe(Effect.asVoid, Effect.scoped, Effect.runPromise),
        clear: (area: StorageArea) => this.#swEval((live) => live.evaluate((target) => browser.storage[target].clear(), area)).pipe(Effect.asVoid, Effect.scoped, Effect.runPromise),
    };

    readonly messages = {
        watch: () => Effect.flatMap(this.#liveWorker(), Extension.#installMessageTap).pipe(Effect.scoped, Effect.runPromise),
        list: () => this.#tappedEval((live) => live.evaluate("globalThis[Symbol.for('@rasm/testing/messages')].list()")).pipe(Effect.flatMap(Schema.decodeUnknownEffect(MessageList)), Effect.scoped, Effect.runPromise),
        clear: () => this.#tappedEval((live) => live.evaluate("globalThis[Symbol.for('@rasm/testing/messages')].clear()")).pipe(Effect.asVoid, Effect.scoped, Effect.runPromise),
        waitFor: (filter: { readonly kind?: MessageItem['kind']; readonly channel?: string; readonly tag?: string } = {}, options: { readonly timeout?: Duration.Input } = {}) =>
            Effect.gen({ self: this }, function* () {
                const live = yield* this.#liveWorker();
                yield* Extension.#installMessageTap(live);
                const id = MutableRef.get(this.#waiterId);
                MutableRef.set(this.#waiterId, id + 1);
                const limit = Option.getOrElse(Duration.fromInput(options.timeout ?? '10 seconds'), () => Duration.seconds(10));
                const raw: unknown = yield* Effect.promise(() =>
                    live.evaluate(
                        ({ wanted, waiterId }) => {
                            const tap: unknown = Reflect.get(globalThis, Symbol.for('@rasm/testing/messages'));
                            return typeof tap === 'object' && tap !== null && 'wait' in tap && typeof tap.wait === 'function' ? Promise.resolve(Reflect.apply(tap.wait, tap, [wanted, waiterId])) : Promise.reject(new TypeError('Message observer is not installed'));
                        },
                        { wanted: filter, waiterId: id },
                    ),
                ).pipe(
                    Effect.timeoutOrElse({
                        duration: limit,
                        orElse: () => Effect.ignoreCause(Effect.promise(() => live.evaluate(`globalThis[Symbol.for('@rasm/testing/messages')]?.cancel(${id})`))).pipe(Effect.andThen(Effect.fail(new Cause.TimeoutError(`No matching extension message arrived within ${Duration.format(limit)}`)))),
                    }),
                );
                return yield* Schema.decodeUnknownEffect(MessageItem)(raw);
            }).pipe(Effect.scoped, Effect.runPromise),
    };

    private constructor(params: { readonly worker: Worker; readonly folder: string; readonly context: BrowserContext; readonly browser: CDPSession; readonly scope: Scope.Closeable }) {
        this.#worker = MutableRef.make(params.worker);
        this.#id = new URL(params.worker.url()).host;
        this.#folder = params.folder;
        this.#context = params.context;
        this.#browser = params.browser;
        this.#scope = params.scope;
    }

    get worker(): Worker {
        return MutableRef.get(this.#worker);
    }

    get id(): string {
        return this.#id;
    }

    static readonly test = test.extend<{ readonly extension: Extension; readonly zeroErrors: void }, { readonly built: { readonly folder: string; readonly root: string; readonly manifest: typeof Unpacked.Type }; readonly launched: BrowserContext }>({
        built: [
            ({}, use, { config: { configFile } }) =>
                Effect.gen(function* () {
                    const { name } = yield* Effect.flatMap(Effect.fromNullishOr(configFile), (file) => Schema.decodeUnknownEffect(Named)(readJsonFile(join(dirname(file), 'package.json'))));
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
                                    Option.flatMap((file) => Schema.decodeOption(Unpacked)(readFileSync(file, 'utf-8'))),
                                    Option.map((manifest) => ({ ...output, manifest })),
                                ),
                                Function.constVoid,
                            ),
                    );
                    const built = yield* Option.filter(Array.head(builds), () => builds.length === 1).pipe(Effect.fromOption(() => new Cause.UnknownError(builds, `${name} reads ${builds.length} unpacked Manifest V3 extensions from the outputs its dependencies declare, and a suite loads exactly one`)));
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
                            const previous = env['PW_CHROMIUM_ATTACH_TO_OTHER'];
                            env['PW_CHROMIUM_ATTACH_TO_OTHER'] = '1';
                            return previous;
                        }),
                        (previous) =>
                            Effect.sync(() => {
                                if (previous === undefined) {
                                    Reflect.deleteProperty(env, 'PW_CHROMIUM_ATTACH_TO_OTHER');
                                    return;
                                }
                                env['PW_CHROMIUM_ATTACH_TO_OTHER'] = previous;
                            }),
                    );
                    const context = yield* Effect.acquireDisposable(Effect.promise(() => chromium.launchPersistentContext('', { ...launchOptions, args, ...stated, ...contextOptions, headless, channel: 'chromium', ignoreDefaultArgs: ['--disable-extensions'] })));
                    yield* Effect.promise(() => use(context));
                }).pipe(Effect.scoped, Effect.runPromise),
            { scope: 'worker' },
        ],
        context: ({ launched, built: { folder } }, use) =>
            Effect.gen(function* () {
                const open = new Set(launched.pages());
                const browser = yield* Effect.acquireRelease(
                    Effect.flatMap(Effect.fromNullishOr(launched.browser()), (held) => Effect.promise(() => held.newBrowserCDPSession())),
                    (session) => Effect.ignoreCause(Effect.promise(() => session.detach())),
                );
                yield* Effect.acquireRelease(
                    Effect.promise(() => browser.send('Extensions.loadUnpacked', { path: folder })),
                    ({ id }) => Effect.ignoreCause(Effect.promise(() => browser.send('Extensions.uninstall', { id }))),
                );
                yield* Effect.addFinalizer(() => Effect.promise(() => launched.unrouteAll({ behavior: 'ignoreErrors' })));
                yield* Effect.addFinalizer(() => Effect.forEach(new Set(launched.pages()).difference(open), (page) => Effect.ignoreCause(Effect.promise(() => page.close())), { discard: true }));
                yield* Effect.promise(() => use(launched));
            }).pipe(Effect.scoped, Effect.runPromise),
        extension: ({ context, built: { folder } }, use) =>
            Effect.gen(function* () {
                const worker = yield* Option.match(Array.head(context.serviceWorkers()), { onSome: Effect.succeed, onNone: () => Effect.promise(() => context.waitForEvent('serviceworker')) });
                yield* Extension.#activated(worker);
                const browser = yield* Effect.acquireRelease(
                    Effect.flatMap(Effect.fromNullishOr(context.browser()), (held) => Effect.promise(() => held.newBrowserCDPSession())),
                    (session) => Effect.ignoreCause(Effect.promise(() => session.detach())),
                );
                const scope = yield* Scope.make();
                yield* Effect.addFinalizer(() => Scope.close(scope, Exit.void));
                const extension = new Extension({ worker, folder, context, browser, scope });
                yield* extension.#observeWorkers();
                yield* Effect.promise(() => use(extension));
            }).pipe(Effect.scoped, Effect.runPromise),
        zeroErrors: [
            ({ context, extension }, use) =>
                Effect.gen(function* () {
                    const captured = MutableRef.make<readonly string[]>([]);
                    const onWebError = (error: WebError) => {
                        MutableRef.update(captured, Array.append(`pageerror (${error.page()?.url() ?? 'unknown'}): ${error.error().message}`));
                    };
                    const onConsole = (message: ConsoleMessage) => {
                        if (message.type() === 'error') {
                            MutableRef.update(captured, Array.append(`console.error: ${message.text()}`));
                        }
                    };
                    const off = () => {
                        context.off('weberror', onWebError);
                        context.off('console', onConsole);
                    };
                    context.on('weberror', onWebError);
                    context.on('console', onConsole);
                    yield* Effect.addFinalizer(() => Effect.sync(off));
                    yield* Effect.promise(() => use());
                    off();
                    expect([...MutableRef.get(captured), ...extension.#errors], 'unexpected uncaught pageerror, console.error, or service worker runtime error').toEqual([]);
                }).pipe(Effect.scoped, Effect.runPromise),
            { auto: true },
        ],
    });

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
                held?.addEventListener('statechange', () => {
                    outcomes.get(held.state)?.();
                });
                outcomes.get(held?.state)?.();
                return promise;
            }),
        );
    }

    static #installMessageTap(live: Worker) {
        return Effect.promise(() =>
            live.evaluate(() => {
                const key = Symbol.for('@rasm/testing/messages');
                if (key in globalThis) {
                    return;
                }
                const state: { events: readonly { readonly kind: string; readonly channel: string; readonly payload: unknown }[]; cursor: number } = { events: [], cursor: 0 };
                const waiters = new Map<number, { readonly matches: (entry: { readonly kind: string; readonly channel: string; readonly payload: unknown }) => boolean; readonly resolve: (entry: unknown) => void }>();
                const summarize = (value: unknown): unknown => {
                    if (value instanceof Blob || value instanceof ArrayBuffer || ArrayBuffer.isView(value)) {
                        return value instanceof Blob ? { _blob: true, type: value.type, size: value.size } : { _bytes: value.byteLength };
                    }
                    if (globalThis.Array.isArray(value)) {
                        return value.map(summarize);
                    }
                    return typeof value === 'object' && value !== null
                        ? Reflect.ownKeys(value).reduce<Record<string, unknown>>((acc, prop) => {
                              if (typeof prop === 'string') {
                                  Reflect.set(acc, prop, summarize(Reflect.get(value, prop)));
                              }
                              return acc;
                          }, {})
                        : value;
                };
                const record = (kind: string, channel: string, payload: unknown) => {
                    const entry = { kind, channel, payload: summarize(payload) };
                    state.events = [...state.events, entry];
                    const matched = globalThis.Array.from(waiters).find(([, waiter]) => waiter.matches(entry));
                    if (matched !== undefined) {
                        state.cursor = state.events.length;
                        waiters.delete(matched[0]);
                        matched[1].resolve(entry);
                    }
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
                Reflect.set(globalThis, key, {
                    list: () => [...state.events],
                    clear: () => {
                        state.events = [];
                        state.cursor = 0;
                    },
                    cancel: (id: number) => waiters.delete(id),
                    wait: (wanted: { readonly kind?: string; readonly channel?: string; readonly tag?: string }, id: number) => {
                        const matches = (entry: { readonly kind: string; readonly channel: string; readonly payload: unknown }) =>
                            (wanted.kind === undefined || entry.kind === wanted.kind) && (wanted.channel === undefined || entry.channel === wanted.channel) && (wanted.tag === undefined || (typeof entry.payload === 'object' && entry.payload !== null && '_tag' in entry.payload && entry.payload._tag === wanted.tag));
                        const hit = state.events.findIndex((entry, index) => index >= state.cursor && matches(entry));
                        if (hit !== -1) {
                            state.cursor = hit + 1;
                            return Promise.resolve(state.events[hit]);
                        }
                        const { promise, resolve } = Promise.withResolvers<unknown>();
                        waiters.set(id, { matches, resolve });
                        return promise;
                    },
                });
            }),
        );
    }

    #trackWorker(worker: Worker) {
        return Effect.gen({ self: this }, function* () {
            const target = yield* this.#targets('service_worker').pipe(
                Effect.flatMap((infos) => Option.fromUndefinedOr(infos.find(({ url }) => url === worker.url())).pipe(Effect.fromOption(() => new Cause.UnknownError(infos, `No service_worker CDP target found for ${worker.url()}`)))),
                Effect.retry(Schedule.max([Schedule.spaced('25 millis'), Schedule.recurs(20)])),
            );
            const { sessionId } = yield* Effect.promise(() => this.#browser.send('Target.attachToTarget', { targetId: target.targetId, flatten: false }));
            const onMessage = (event: { readonly sessionId: string; readonly message: string }) => {
                if (event.sessionId !== sessionId) {
                    return;
                }
                const parsed = decodeTargetMessage(event.message);
                if (Option.isNone(parsed) || parsed.value.method !== 'Runtime.exceptionThrown' || parsed.value.params === undefined) {
                    return;
                }
                const decoded = decodeExceptionEvent(parsed.value.params);
                if (Option.isSome(decoded)) {
                    const { exceptionDetails } = decoded.value;
                    this.#errors.push(`service-worker exception: ${exceptionDetails.exception?.description ?? exceptionDetails.text}`);
                }
            };
            const detach = Effect.sync(() => this.#browser.off('Target.receivedMessageFromTarget', onMessage)).pipe(Effect.andThen(Effect.promise(() => this.#browser.send('Target.detachFromTarget', { sessionId }).catch(() => undefined))));
            MutableRef.set(this.#detachWorker, detach);
            this.#browser.on('Target.receivedMessageFromTarget', onMessage);
            yield* Scope.addFinalizer(this.#scope, detach);
            yield* Effect.promise(() => this.#browser.send('Target.sendMessageToTarget', { sessionId, message: Formatter.formatJson({ id: 1, method: 'Runtime.enable' }) }));
        });
    }

    #observeWorkers() {
        return Effect.gen({ self: this }, function* () {
            const runFork = Effect.runForkWith(yield* Effect.context<never>());
            yield* this.#trackWorker(this.worker);
            const onServiceWorker = (next: Worker) => {
                const current = MutableRef.get(this.#worker);
                if (new URL(next.url()).host !== this.#id || (this.#context.serviceWorkers().includes(current) && next !== current)) {
                    return;
                }
                MutableRef.set(this.#worker, next);
                this.#trackWorker(next).pipe(
                    Effect.catchCause((cause) =>
                        Effect.sync(() => {
                            this.#errors.push(`service-worker attach failed: ${Cause.pretty(cause)}`);
                        }),
                    ),
                    runFork,
                );
            };
            this.#context.on('serviceworker', onServiceWorker);
            yield* Scope.addFinalizer(
                this.#scope,
                Effect.sync(() => this.#context.off('serviceworker', onServiceWorker)),
            );
            yield* Scope.addFinalizer(this.#scope, Effect.forEach([...this.#sessions.values()], (session) => Effect.ignoreCause(Effect.promise(() => session.detach())), { discard: true }).pipe(Effect.andThen(Effect.sync(() => this.#sessions.clear()))));
        });
    }

    // --- [TARGETS]

    #swEval<A>(run: (live: Worker) => Promise<A>) {
        return Effect.flatMap(this.#liveWorker(), (live) => Effect.promise(() => run(live)));
    }

    #tappedEval<A>(run: (live: Worker) => Promise<A>) {
        return Effect.flatMap(this.#liveWorker(), (live) => Extension.#installMessageTap(live).pipe(Effect.andThen(Effect.promise(() => run(live)))));
    }

    #targets(type: 'tab' | 'service_worker' | 'page') {
        return Effect.promise(() => this.#browser.send('Target.getTargets', { filter: [{ type }] })).pipe(Effect.map(({ targetInfos }) => targetInfos));
    }

    #cdp(target: Page | Frame) {
        return Effect.acquireRelease(
            Effect.promise(() => this.#context.newCDPSession(target)),
            (session) => Effect.ignoreCause(Effect.promise(() => session.detach())),
        );
    }

    #windowId(page: Page) {
        return this.#tabbed(page).pipe(
            Effect.flatMap(({ targetId }) => Effect.promise(() => this.#browser.send('Browser.getWindowForTarget', { targetId }))),
            Effect.map(({ windowId }) => windowId),
        );
    }

    #applyReducedTransparency(target: Page | Frame, enabled: boolean) {
        return UndefinedOr.match(this.#sessions.get(target), {
            onDefined: Effect.succeed,
            onUndefined: () => Effect.promise(() => this.#context.newCDPSession(target)).pipe(Effect.tap((session) => Effect.sync(() => this.#sessions.set(target, session)))),
        }).pipe(
            Effect.flatMap((session) => Effect.promise(() => session.send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-reduced-transparency', value: enabled ? 'reduce' : '' }] }))),
            Effect.asVoid,
        );
    }

    #tabOwnsPage(tabTargetId: string, pageTargetId: string) {
        return Effect.gen({ self: this }, function* () {
            const { sessionId } = yield* Effect.acquireRelease(
                Effect.promise(() => this.#browser.send('Target.attachToTarget', { targetId: tabTargetId, flatten: false })),
                ({ sessionId: attached }) => Effect.ignoreCause(Effect.promise(() => this.#browser.send('Target.detachFromTarget', { sessionId: attached }))),
            );
            const owns = MutableRef.make(false);
            const settled = yield* Deferred.make<boolean>();
            const onMessage = (event: { readonly sessionId: string; readonly message: string }) => {
                if (event.sessionId !== sessionId) {
                    return;
                }
                const parsed = decodeTargetMessage(event.message);
                if (Option.isNone(parsed)) {
                    return;
                }
                const { id, method, params } = parsed.value;
                if (method === 'Target.attachedToTarget' && params !== undefined && Option.exists(decodeAttachedTarget(params), ({ targetInfo }) => targetInfo.targetId === pageTargetId)) {
                    MutableRef.set(owns, true);
                }
                if (id === 1) {
                    Deferred.doneUnsafe(settled, owns.pipe(MutableRef.get, Exit.succeed));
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
            const { targetInfo } = yield* Effect.flatMap(this.#cdp(page), (session) => Effect.promise(() => session.send('Target.getTargetInfo')));
            const allTabs = yield* this.#targets('tab');
            const sameContext = targetInfo.browserContextId === undefined ? allTabs : Array.filter(allTabs, ({ browserContextId }) => browserContextId === targetInfo.browserContextId);
            const byUrl = Array.filter(sameContext, ({ url }) => url === targetInfo.url);
            if (byUrl.length === 1) {
                return yield* Array.head(byUrl).pipe(Effect.fromOption(() => new Cause.UnknownError(byUrl, `${targetInfo.url} resolved no tab target`)));
            }
            const candidates = byUrl.length > 1 ? byUrl : sameContext;
            const ownership = yield* Effect.forEach(candidates, (tab) => this.#tabOwnsPage(tab.targetId, targetInfo.targetId).pipe(Effect.map((owns) => ({ tab, owns }))));
            return yield* Array.findFirst(ownership, ({ owns }) => owns).pipe(
                Option.map(({ tab }) => tab),
                Effect.fromOption(() => new Cause.UnknownError(candidates, `No enclosing tab target found for page ${targetInfo.targetId} (${targetInfo.url})`)),
            );
        });
    }

    #liveWorker() {
        return Effect.gen({ self: this }, function* () {
            const runPromise = Effect.runPromiseWith(yield* Effect.context<never>());
            const prefix = `chrome-extension://${this.#id}/`;
            const running = yield* this.#targets('service_worker');
            if (!running.some(({ url }) => url.startsWith(prefix))) {
                const wake = yield* Effect.acquireDisposable(Effect.promise(() => this.#context.newPage()));
                yield* Effect.promise(() => wake.goto(`${prefix}manifest.json`));
                yield* Effect.promise(() => wake.evaluate(() => browser.runtime.sendMessage(null).catch(() => undefined)));
                yield* Effect.promise(() => expect.poll(() => runPromise(this.#targets('service_worker')).then((infos) => infos.some(({ url }) => url.startsWith(prefix)))).toBe(true));
            }
            const active = Array.findFirst(this.#context.serviceWorkers(), (worker) => new URL(worker.url()).host === this.#id);
            const live = yield* Option.match(active, {
                onSome: Effect.succeed,
                onNone: () => Effect.promise(() => this.#context.waitForEvent('serviceworker', { predicate: (worker) => new URL(worker.url()).host === this.#id, timeout: 10_000 })),
            });
            MutableRef.set(this.#worker, live);
            yield* Extension.#activated(live);
            return live;
        });
    }

    // --- [ACTIONS]

    act(page: Page) {
        return Effect.gen({ self: this }, function* () {
            const { targetId } = yield* this.#tabbed(page);
            const trigger = Effect.promise(() => this.#browser.send('Extensions.triggerAction', { id: this.#id, targetId }));
            if (this.#context.serviceWorkers().some((worker) => new URL(worker.url()).host === this.#id)) {
                yield* trigger;
                return;
            }
            const [woken] = yield* Effect.all([Effect.promise(() => this.#context.waitForEvent('serviceworker', (worker) => new URL(worker.url()).host === this.#id)).pipe(Effect.timeoutOption('2 seconds')), trigger], { concurrency: 'unbounded' });
            if (Option.isSome(woken)) {
                MutableRef.set(this.#worker, woken.value);
                yield* Extension.#activated(woken.value);
            }
        }).pipe(Effect.asVoid, Effect.scoped, Effect.runPromise);
    }

    command(name: string, page?: Page) {
        return Effect.gen({ self: this }, function* () {
            if (name === '_execute_action') {
                const target = yield* Option.orElse(Option.fromUndefinedOr(page), () => Array.head(this.#context.pages())).pipe(Effect.fromOption(() => new Cause.UnknownError(name, 'No page open for _execute_action')));
                yield* Effect.promise(() => this.act(target));
                return;
            }
            const windowId = yield* Option.fromUndefinedOr(page).pipe(
                Option.map((target) => Effect.promise(() => target.bringToFront()).pipe(Effect.andThen(this.#windowId(target)))),
                Effect.transposeOption,
            );
            const live = yield* this.#liveWorker();
            const query: chrome.tabs.QueryInfo = Option.match(windowId, { onNone: () => ({ active: true, lastFocusedWindow: true }), onSome: (id) => ({ active: true, windowId: id }) });
            const tab = yield* Effect.promise(() => live.evaluate((info) => browser.tabs.query(info).then(([found]) => found), query));
            yield* Effect.promise(() =>
                live.evaluate(
                    ([command, activeTab]) => {
                        const dispatch: unknown = Reflect.get(browser.commands.onCommand, 'dispatch');
                        if (typeof dispatch !== 'function') {
                            throw new TypeError('browser.commands.onCommand.dispatch is unavailable');
                        }
                        Reflect.apply(dispatch, browser.commands.onCommand, [command, activeTab]);
                    },
                    [name, tab] as const,
                ),
            );
        }).pipe(Effect.asVoid, Effect.scoped, Effect.runPromise);
    }

    popup(page: Page, trigger?: () => Promise<unknown>): Promise<Page> {
        return Effect.gen({ self: this }, function* () {
            const { targetId } = yield* this.#tabbed(page);
            const prefix = `chrome-extension://${this.#id}/`;
            const discovered = yield* Deferred.make<Page>();
            const cleanups = new Set<() => void>();
            const check = (candidate: Page) => {
                if (candidate.url().startsWith(prefix)) {
                    Deferred.doneUnsafe(discovered, Exit.succeed(candidate));
                }
            };
            const onPage = (candidate: Page) => {
                check(candidate);
                const onNav = () => check(candidate);
                candidate.on('framenavigated', onNav);
                cleanups.add(() => {
                    candidate.off('framenavigated', onNav);
                });
            };
            this.#context.on('page', onPage);
            yield* Effect.addFinalizer(() =>
                Effect.sync(() => {
                    this.#context.off('page', onPage);
                    cleanups.forEach((off) => off());
                }),
            );
            yield* Effect.promise(() => (trigger === undefined ? this.#browser.send('Extensions.triggerAction', { id: this.#id, targetId }) : trigger()));
            const opened = yield* Deferred.await(discovered).pipe(Effect.timeoutOrElse({ duration: '10 seconds', orElse: () => Effect.fail(new Cause.TimeoutError(`No popup opened for ${this.#id} on ${page.url()}`)) }));
            yield* Effect.promise(() => opened.waitForLoadState('load'));
            return opened;
        }).pipe(Effect.scoped, Effect.runPromise);
    }

    toolbar(page: Page) {
        return Effect.gen({ self: this }, function* () {
            const windowId = yield* this.#windowId(page);
            const live = yield* this.#liveWorker();
            const tabId = yield* Effect.promise(() => live.evaluate((query) => browser.tabs.query(query).then(([tab]) => tab?.id ?? browser.tabs.TAB_ID_NONE), { active: true, windowId }));
            return yield* Effect.all({ badge: Effect.promise(() => live.evaluate((details) => browser.action.getBadgeText(details), { tabId })), title: Effect.promise(() => live.evaluate((details) => browser.action.getTitle(details), { tabId })) });
        }).pipe(Effect.scoped, Effect.runPromise);
    }

    stop(page: Page) {
        return Effect.gen({ self: this }, function* () {
            const runPromise = Effect.runPromiseWith(yield* Effect.context<never>());
            yield* MutableRef.get(this.#detachWorker);
            MutableRef.set(this.#detachWorker, Effect.void);
            const session = yield* this.#cdp(page);
            yield* Effect.promise(() => session.send('ServiceWorker.enable'));
            yield* Effect.promise(() => session.send('ServiceWorker.stopAllWorkers'));
            yield* Effect.promise(() => expect.poll(() => runPromise(this.#targets('service_worker')).then((running) => running.some(({ url }) => url.startsWith(`chrome-extension://${this.#id}/`)))).toBe(false));
        }).pipe(Effect.scoped, Effect.runPromise);
    }

    evaluate(page: Page, expression: string) {
        return Effect.gen({ self: this }, function* () {
            const session = yield* this.#cdp(page);
            const worlds = new Set<{ readonly id: number; readonly origin: string }>();
            const onContext = ({ context }: { readonly context: { readonly id: number; readonly origin: string } }) => {
                worlds.add(context);
            };
            session.on('Runtime.executionContextCreated', onContext);
            yield* Effect.addFinalizer(() => Effect.sync(() => session.off('Runtime.executionContextCreated', onContext)));
            yield* Effect.promise(() => session.send('Runtime.enable'));
            const { id } = yield* Array.findLast(worlds, ({ origin }) => origin === `chrome-extension://${this.#id}`).pipe(Effect.fromOption(() => new Cause.UnknownError(worlds, `${page.url()} holds no isolated world of ${this.#id}, which the extension's first script injection into the page creates`)));
            const { result, exceptionDetails } = yield* Effect.promise(() => session.send('Runtime.evaluate', { contextId: id, expression, returnByValue: true, awaitPromise: true }));
            return yield* UndefinedOr.match(exceptionDetails, {
                onUndefined: () => Effect.succeed<unknown>(result.value),
                onDefined: (thrown) => Effect.fail(new Cause.UnknownError(thrown, `${expression} throws in the isolated world of ${this.#id}: ${thrown.text}`)),
            });
        }).pipe(Effect.scoped, Effect.runPromise);
    }

    emulateReducedTransparency(target: Page | Frame, enabled: boolean) {
        return Effect.gen({ self: this }, function* () {
            if (!('frames' in target)) {
                yield* this.#applyReducedTransparency(target, enabled);
                return;
            }
            const first = !this.#transparency.has(target);
            this.#transparency.set(target, enabled);
            if (first) {
                const runFork = Effect.runForkWith(yield* Effect.context<never>());
                const onFrame = (frame: Frame) => {
                    const active = this.#transparency.get(target);
                    if (active !== undefined && frame !== target.mainFrame()) {
                        this.#applyReducedTransparency(frame, active).pipe(Effect.ignoreCause, runFork);
                    }
                };
                const onDetach = (frame: Frame) => {
                    this.#sessions.delete(frame);
                };
                target.on('frameattached', onFrame);
                target.on('framenavigated', onFrame);
                target.on('framedetached', onDetach);
                yield* Scope.addFinalizer(
                    this.#scope,
                    Effect.sync(() => {
                        target.off('frameattached', onFrame);
                        target.off('framenavigated', onFrame);
                        target.off('framedetached', onDetach);
                        this.#transparency.delete(target);
                    }),
                );
            }
            yield* this.#applyReducedTransparency(target, enabled);
            yield* Effect.forEach(
                target.frames().filter((frame) => frame !== target.mainFrame()),
                (frame) => Effect.ignoreCause(this.#applyReducedTransparency(frame, enabled)),
                { discard: true },
            );
        }).pipe(Effect.runPromise);
    }

    reload(options?: { readonly enableInIncognito?: boolean }) {
        return Effect.gen({ self: this }, function* () {
            const params = options?.enableInIncognito === undefined ? { path: this.#folder } : { path: this.#folder, enableInIncognito: options.enableInIncognito };
            const [reloaded] = yield* Effect.all([Effect.promise(() => this.#context.waitForEvent('serviceworker', (worker) => new URL(worker.url()).host === this.#id)), Effect.promise(() => this.#browser.send('Extensions.loadUnpacked', params))], { concurrency: 'unbounded' });
            MutableRef.set(this.#worker, reloaded);
            yield* Extension.#activated(reloaded);
            yield* this.#trackWorker(reloaded);
            return reloaded;
        }).pipe(Effect.runPromise);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Extension };
