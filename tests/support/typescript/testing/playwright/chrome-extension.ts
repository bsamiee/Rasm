import { existsSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import process from 'node:process';
import { getOutputsForTargetAndConfiguration, readCachedProjectGraph, readJsonFile, workspaceRoot } from '@nx/devkit';
import { type BrowserContext, type CDPSession, type ConsoleMessage, chromium, expect, type Page, test, type WebError, type Worker } from '@playwright/test';
import { Array, Cause, Deferred, Effect, Formatter, Function, Option, Predicate, Record, Result, Schema, UndefinedOr } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

class Unpacked extends Schema.Opaque<Unpacked>()(Schema.StructWithRest(Schema.Struct({ manifest_version: Schema.Literal(3), name: Schema.NonEmptyString, version: Schema.NonEmptyString, default_locale: Schema.optionalKey(Schema.NonEmptyString) }), [Schema.Record(Schema.String, Schema.Unknown)])) {}

const decodeNamed = Schema.decodeUnknownEffect(Schema.Struct({ name: Schema.String }));
const decodeUnpacked = Schema.decodeOption(Schema.fromJsonString(Unpacked));
const decodeTargetMessage = Schema.decodeUnknownOption(Schema.fromJsonString(Schema.Union([Schema.Struct({ id: Schema.Literal(1) }), Schema.Struct({ method: Schema.Literal('Target.attachedToTarget'), params: Schema.Struct({ targetInfo: Schema.Struct({ targetId: Schema.String }) }) })])));

// --- [OPERATIONS] ----------------------------------------------------------------------

const waitActivated = (worker: Worker) =>
    Effect.promise(() =>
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

const attached = (context: BrowserContext, page: Page) =>
    Effect.acquireRelease(
        Effect.promise(() => context.newCDPSession(page)),
        (session) => Effect.ignoreCause(Effect.promise(() => session.detach())),
    );

const loadUnpacked = (context: BrowserContext, browser: CDPSession, unpacked: { readonly path: string; readonly enableInIncognito?: boolean }) =>
    Effect.promise((signal) => {
        const loading = browser.send('Extensions.loadUnpacked', unpacked);
        return Promise.all([context.waitForEvent('serviceworker', { predicate: (candidate) => loading.then(({ id }) => new URL(candidate.url()).host === id), signal }), loading]);
    });

// --- [SERVICES] ------------------------------------------------------------------------

class ServiceWorkers {
    readonly #session: CDPSession;
    readonly #versions = new Map<string, { readonly versionId: string; readonly scriptURL: string; readonly runningStatus: string }>();
    readonly errors = new Set<string>();

    private constructor(session: CDPSession) {
        this.#session = session;
        session.on('ServiceWorker.workerVersionUpdated', ({ versions }) => {
            versions.forEach((version) => {
                this.#versions.set(version.versionId, version);
            });
        });
        session.on('ServiceWorker.workerErrorReported', ({ errorMessage }) => {
            this.errors.add(`service worker error: ${errorMessage.errorMessage}`);
        });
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
        );
    }

    #under(scope: string) {
        return this.#versions
            .values()
            .filter(({ scriptURL }) => scriptURL.startsWith(scope))
            .toArray();
    }
}

class ChromeExtension {
    // --- [LIFECYCLE]

    #worker: Worker;
    readonly #folder: string;
    readonly #context: BrowserContext;
    readonly #devtools: CDPSession;
    readonly #serviceWorkers: ServiceWorkers;
    readonly id: string;

    private constructor(worker: Worker, folder: string, context: BrowserContext, devtools: CDPSession, serviceWorkers: ServiceWorkers) {
        this.#worker = worker;
        this.#folder = folder;
        this.#context = context;
        this.#devtools = devtools;
        this.#serviceWorkers = serviceWorkers;
        this.id = new URL(worker.url()).host;
    }

    get worker(): Worker {
        return this.#worker;
    }

    get #root() {
        return new URL('/', this.#worker.url()).href;
    }

    liveWorker(): Promise<Worker> {
        return this.#serviceWorkers.start(this.#root).pipe(
            Effect.map(() => this.#worker),
            Effect.runPromise,
        );
    }

    stop() {
        return this.#serviceWorkers.stop(this.#root).pipe(Effect.runPromise);
    }

    reload({ enableInIncognito }: { readonly enableInIncognito: boolean }) {
        return loadUnpacked(this.#context, this.#devtools, { path: this.#folder, enableInIncognito }).pipe(
            Effect.map(([reloaded]) => {
                this.#worker = reloaded;
                return reloaded;
            }),
            Effect.tap(waitActivated),
            Effect.runPromise,
        );
    }

    allowFileAccess(fileAccess: boolean) {
        return Effect.gen({ self: this }, function* () {
            const settings = yield* Effect.acquireRelease(
                Effect.promise(() => this.#context.newPage()),
                (page) => Effect.promise(() => page.close()),
            );
            yield* Effect.promise(() => settings.goto('chrome://extensions'));
            const reloaded = yield* Effect.promise(() =>
                settings.evaluate(
                    `(async ({ extensionId, fileAccess }) => { const { developerPrivate } = chrome; const { fileAccess: { isActive } } = await developerPrivate.getExtensionInfo(extensionId); const loaded = new Promise((resolve) => { const listen = ({ event_type, item_id }) => { if (item_id === extensionId && event_type === 'LOADED') { developerPrivate.onItemStateChanged.removeListener(listen); resolve(true); } }; developerPrivate.onItemStateChanged.addListener(listen); }); return isActive === fileAccess ? false : developerPrivate.updateExtensionConfiguration({ extensionId, fileAccess }).then(() => loaded); })(${Formatter.formatJson({ extensionId: this.id, fileAccess })})`,
                ),
            );
            const [worker] = yield* reloaded === true ? loadUnpacked(this.#context, this.#devtools, { path: this.#folder }) : Effect.succeed([this.#worker] as const);
            this.#worker = worker;
            yield* waitActivated(worker);
        }).pipe(Effect.scoped, Effect.runPromise);
    }

    // --- [PAGES]

    act(page: Page) {
        const devtools = this.#devtools;
        const { id } = this;
        return Effect.gen({ self: this }, function* () {
            const { targetInfo } = yield* Effect.flatMap(attached(this.#context, page), (session) => Effect.promise(() => session.send('Target.getTargetInfo')));
            const { targetInfos } = yield* Effect.promise(() => devtools.send('Target.getTargets', { filter: [{ type: 'tab' }] }));
            const sameContext = targetInfo.browserContextId === undefined ? targetInfos : Array.filter(targetInfos, ({ browserContextId }) => browserContextId === targetInfo.browserContextId);
            const sameUrl = Array.filter(sameContext, ({ url }) => url === targetInfo.url);
            const encloses = Effect.fnUntraced(function* (targetId: string) {
                const { sessionId } = yield* Effect.acquireRelease(
                    Effect.promise(() => devtools.send('Target.attachToTarget', { targetId, flatten: false })),
                    (held) => Effect.ignoreCause(Effect.promise(() => devtools.send('Target.detachFromTarget', held))),
                );
                const children = new Set<string>();
                const listed = yield* Deferred.make<void>();
                const onMessage = (event: { readonly sessionId: string; readonly message: string }): void => {
                    Option.liftPredicate(event, (received) => received.sessionId === sessionId).pipe(
                        Option.flatMap(({ message }) => decodeTargetMessage(message)),
                        Option.map((message) => ('id' in message ? Deferred.doneUnsafe(listed, Effect.void) : children.add(message.params.targetInfo.targetId))),
                    );
                };
                devtools.on('Target.receivedMessageFromTarget', onMessage);
                yield* Effect.addFinalizer(() => Effect.sync(() => devtools.off('Target.receivedMessageFromTarget', onMessage)));
                yield* Effect.promise(() => devtools.send('Target.sendMessageToTarget', { sessionId, message: Formatter.formatJson({ id: 1, method: 'Target.setAutoAttach', params: { autoAttach: true, waitForDebuggerOnStart: false, flatten: false } }) }));
                yield* Deferred.await(listed);
                return children.has(targetInfo.targetId);
            }, Effect.scoped);
            const tab = yield* sameUrl.length === 1
                ? Effect.fromOption(Array.head(sameUrl))
                : Effect.filter(sameUrl.length > 1 ? sameUrl : sameContext, ({ targetId }) => encloses(targetId)).pipe(Effect.flatMap((enclosing) => Effect.fromOption(Array.head(enclosing), () => new Cause.UnknownError(targetInfos, `No enclosing tab target found for page ${targetInfo.targetId} (${targetInfo.url})`))));
            yield* Effect.promise(() => devtools.send('Extensions.triggerAction', { id, targetId: tab.targetId }));
        }).pipe(Effect.scoped, Effect.runPromise);
    }

    command(name: string, page: Page) {
        return Effect.promise(() => page.bringToFront()).pipe(
            Effect.andThen(this.#activeTab(page)),
            Effect.flatMap(({ live, tab }) =>
                Effect.promise(() =>
                    live.evaluate(
                        ([command, active]) => {
                            const dispatch: unknown = Reflect.get(browser.commands.onCommand, 'dispatch');
                            return typeof dispatch === 'function' ? Promise.resolve(Reflect.apply(dispatch, browser.commands.onCommand, [command, active])) : Promise.reject(new TypeError('browser.commands.onCommand.dispatch is unavailable'));
                        },
                        [name, tab] as const,
                    ),
                ),
            ),
            Effect.asVoid,
            Effect.runPromise,
        );
    }

    popup(page: Page): Promise<Page> {
        const opened = this.#context.waitForEvent('page', {
            predicate: (candidate) =>
                candidate
                    .waitForLoadState('load')
                    .then(() => candidate.url().startsWith(this.#root))
                    .catch(() => false),
        });
        return Promise.all([opened, this.act(page)]).then(([popup]) => popup);
    }

    toolbar(page: Page) {
        return this.#activeTab(page).pipe(
            Effect.flatMap(({ live, tab }) => Effect.promise(() => live.evaluate((tabId) => Promise.all([browser.action.getBadgeText({ tabId }), browser.action.getTitle({ tabId })]).then(([badge, title]) => ({ badge, title })), tab?.id ?? -1))),
            Effect.runPromise,
        );
    }

    evaluate(page: Page, expression: string) {
        return Effect.gen({ self: this }, function* () {
            const session = yield* attached(this.#context, page);
            const worlds = new Set<{ readonly id: number; readonly origin: string }>();
            session.on('Runtime.executionContextCreated', ({ context }) => {
                worlds.add(context);
            });
            yield* Effect.promise(() => session.send('Runtime.enable'));
            const { id } = yield* Array.findLast(worlds, ({ origin }) => origin === `chrome-extension://${this.id}`).pipe(Effect.fromOption(() => new Cause.UnknownError(worlds, `${page.url()} holds no isolated world of ${this.id}, which the extension's first script injection into the page creates`)));
            const { result, exceptionDetails } = yield* Effect.promise(() => session.send('Runtime.evaluate', { contextId: id, expression, returnByValue: true, awaitPromise: true }));
            return yield* UndefinedOr.match(exceptionDetails, { onUndefined: () => Effect.succeed<unknown>(result.value), onDefined: (thrown) => Effect.fail(new Cause.UnknownError(thrown, `${expression} throws in the isolated world of ${this.id}: ${thrown.text}`)) });
        }).pipe(Effect.scoped, Effect.runPromise);
    }

    #activeTab(page: Page) {
        return Effect.gen({ self: this }, function* () {
            const { windowId } = yield* Effect.flatMap(attached(this.#context, page), (session) => Effect.promise(() => session.send('Browser.getWindowForTarget')));
            const live = yield* Effect.promise(() => this.liveWorker());
            const tab = yield* Effect.promise(() => live.evaluate((query) => browser.tabs.query(query).then(([found]) => found), { active: true, windowId }));
            return { live, tab };
        }).pipe(Effect.scoped);
    }

    // --- [FIXTURES]

    static readonly test = test.extend<{ readonly extension: ChromeExtension; readonly zeroErrors: void }, { readonly built: { readonly folder: string; readonly root: string; readonly manifest: Unpacked }; readonly launched: BrowserContext }>({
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
                const browser = yield* Effect.acquireRelease(
                    Effect.flatMap(Effect.fromNullishOr(launched.browser()), (held) => Effect.promise(() => held.newBrowserCDPSession())),
                    (session) => Effect.ignoreCause(Effect.promise(() => session.detach())),
                );
                const tabs = Effect.promise(() => browser.send('Target.getTargets', { filter: [{ type: 'tab' }] })).pipe(Effect.map(({ targetInfos }) => new Set(targetInfos.map(({ targetId }) => targetId))));
                const open = yield* tabs;
                const pages = new Set(launched.pages());
                yield* Effect.addFinalizer(() => Effect.promise(() => launched.unrouteAll({ behavior: 'ignoreErrors' })));
                yield* Effect.addFinalizer(() => Effect.flatMap(tabs, (left) => Effect.forEach(left.difference(open), (targetId) => Effect.ignoreCause(Effect.promise(() => browser.send('Target.closeTarget', { targetId }))), { discard: true })));
                yield* Effect.addFinalizer(() => Effect.forEach(new Set(launched.pages()).difference(pages), (page) => Effect.ignoreCause(Effect.promise(() => page.close())), { discard: true }));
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
                    Effect.flatMap((anchor) =>
                        Effect.acquireRelease(
                            Effect.promise(() => context.newCDPSession(anchor)),
                            (session) => Effect.ignoreCause(Effect.promise(() => session.detach())),
                        ),
                    ),
                    Effect.flatMap(ServiceWorkers.observe),
                );
                const [worker] = yield* Effect.acquireRelease(loadUnpacked(context, browser, { path: folder }), ([loaded, { id }]) =>
                    Effect.tryPromise({ try: () => browser.send('Extensions.uninstall', { id }), catch: Function.constVoid }).pipe(Effect.andThen(Effect.orDie(serviceWorkers.stopped(new URL('/', loaded.url()).href))), Effect.ignore),
                );
                yield* waitActivated(worker);
                yield* Effect.promise(() => use(new ChromeExtension(worker, folder, context, browser, serviceWorkers)));
            }).pipe(Effect.scoped, Effect.runPromise),
        zeroErrors: [
            ({ context, extension }, use) => {
                const errors = new Set<string | { readonly page: string | undefined; readonly pageerror: string }>();
                const onWebError = (error: WebError) => {
                    errors.add({ page: error.page()?.url(), pageerror: error.error().message });
                };
                const onConsole = (message: ConsoleMessage) => {
                    if (message.type() === 'error') {
                        errors.add(`console.error: ${message.text()}`);
                    }
                };
                context.on('weberror', onWebError);
                context.on('console', onConsole);
                return use()
                    .then(() => expect([...errors.union(extension.#serviceWorkers.errors)], 'unexpected uncaught pageerror, console.error, or service worker runtime error').toStrictEqual([]))
                    .finally(() => {
                        context.off('weberror', onWebError);
                        context.off('console', onConsole);
                    });
            },
            { auto: true },
        ],
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChromeExtension };
