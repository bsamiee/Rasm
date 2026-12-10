import { existsSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { getOutputsForTargetAndConfiguration, readCachedProjectGraph, readJsonFile, workspaceRoot } from '@nx/devkit';
import { type BrowserContext, type CDPSession, chromium, type Page, test, type Worker } from '@playwright/test';
import { Array, Cause, Effect, Option, Predicate, Record, Schema, UndefinedOr } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Named = Schema.Struct({ name: Schema.String });
const Unpacked = Schema.fromJsonString(
    Schema.StructWithRest(
        Schema.Struct({
            manifest_version: Schema.Literal(3),
            name: Schema.NonEmptyString,
            version: Schema.NonEmptyString,
            default_locale: Schema.optionalKey(Schema.NonEmptyString),
        }),
        [Schema.Record(Schema.String, Schema.Unknown)],
    ),
);

// --- [SERVICES] ------------------------------------------------------------------------

class Extension {
    // --- [LIFECYCLE]

    readonly worker: Worker;
    readonly #context: BrowserContext;
    readonly #browser: CDPSession;

    private constructor(worker: Worker, context: BrowserContext, browser: CDPSession) {
        this.worker = worker;
        this.#context = context;
        this.#browser = browser;
    }

    static readonly test = test.extend<{ readonly extension: Extension }, { readonly built: { readonly folder: string; readonly root: string; readonly manifest: typeof Unpacked.Type }; readonly launched: BrowserContext }>({
        built: [
            ({}, use, { config: { configFile } }) =>
                Effect.gen(function* () {
                    const { name } = yield* Effect.flatMap(Effect.fromNullishOr(configFile), (file) => Schema.decodeUnknownEffect(Named)(readJsonFile(join(dirname(file), 'package.json'))));
                    const graph = readCachedProjectGraph();
                    const nodes = Array.getSomes((graph.dependencies[name] ?? []).map(({ target }) => Option.fromNullishOr(graph.nodes[target])));
                    const outputs = nodes.flatMap((node) =>
                        Record.keys(Record.filter(node.data.targets ?? {}, (target) => target.outputs !== undefined)).flatMap((target) => getOutputsForTargetAndConfiguration({ project: node.name, target }, {}, node).map((at) => ({ folder: join(workspaceRoot, at), root: join(workspaceRoot, node.data.root) }))),
                    );
                    const builds = Array.getSomes(
                        Array.dedupeWith(outputs, (one, other) => one.folder === other.folder).map((output) =>
                            Option.liftPredicate(join(output.folder, 'manifest.json'), existsSync).pipe(
                                Option.flatMap((file) => Schema.decodeOption(Unpacked)(readFileSync(file, 'utf-8'))),
                                Option.map((manifest) => ({ ...output, manifest })),
                            ),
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
                    const args = [
                        ...(launchOptions.args ?? []),
                        ...Option.fromUndefinedOr(deviceScaleFactor).pipe(
                            Option.map((factor) => `--force-device-scale-factor=${factor}`),
                            Option.toArray,
                        ),
                    ];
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
                    (session) => Effect.promise(() => session.detach()),
                );
                yield* Effect.acquireRelease(
                    Effect.promise(() => browser.send('Extensions.loadUnpacked', { path: folder })),
                    ({ id }) => Effect.promise(() => browser.send('Extensions.uninstall', { id })),
                );
                yield* Effect.addFinalizer(() => Effect.promise(() => launched.unrouteAll({ behavior: 'ignoreErrors' })));
                yield* Effect.addFinalizer(() => Effect.forEach(new Set(launched.pages()).difference(open), (page) => Effect.promise(() => page.close()), { discard: true }));
                yield* Effect.promise(() => use(launched));
            }).pipe(Effect.scoped, Effect.runPromise),
        extension: ({ context }, use) =>
            Effect.gen(function* () {
                const worker = yield* Option.match(Array.head(context.serviceWorkers()), { onSome: Effect.succeed, onNone: () => Effect.promise(() => context.waitForEvent('serviceworker')) });
                yield* Effect.promise(() =>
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
                const browser = yield* Effect.acquireRelease(
                    Effect.flatMap(Effect.fromNullishOr(context.browser()), (held) => Effect.promise(() => held.newBrowserCDPSession())),
                    (session) => Effect.ignore(Effect.promise(() => session.detach())),
                );
                yield* Effect.promise(() => use(new Extension(worker, context, browser)));
            }).pipe(Effect.scoped, Effect.runPromise),
    });

    // --- [TARGETS]

    get #id() {
        return new URL(this.worker.url()).host;
    }
    #targets(type: 'tab' | 'service_worker') {
        return Effect.promise(() => this.#browser.send('Target.getTargets', { filter: [{ type }] })).pipe(Effect.map(({ targetInfos }) => targetInfos));
    }
    #cdp(page: Page) {
        return Effect.acquireRelease(
            Effect.promise(() => this.#context.newCDPSession(page)),
            (session) => Effect.ignore(Effect.promise(() => session.detach())),
        );
    }
    #inspected(page: Page) {
        return this.#cdp(page).pipe(Effect.tap((session) => Effect.promise(() => session.send('ServiceWorker.enable'))));
    }
    #tabbed(page: Page) {
        return Effect.gen({ self: this }, function* () {
            const { targetInfo } = yield* Effect.flatMap(this.#inspected(page), (session) => Effect.promise(() => session.send('Target.getTargetInfo')));
            const tabs = Array.filter(yield* this.#targets('tab'), ({ url }) => url === targetInfo.url);
            return yield* Option.filter(Array.head(tabs), () => tabs.length === 1).pipe(Effect.fromOption(() => new Cause.UnknownError(tabs, `${targetInfo.url} names ${tabs.length} tabs, and the extension reads and acts on the one tab a page URL names`)));
        });
    }

    // --- [ACTIONS]

    act(page: Page) {
        return Effect.flatMap(this.#tabbed(page), ({ targetId }) => Effect.promise(() => this.#browser.send('Extensions.triggerAction', { id: this.#id, targetId }))).pipe(Effect.asVoid, Effect.scoped, Effect.runPromise);
    }
    toolbar(page: Page) {
        return Effect.gen({ self: this }, function* () {
            const { targetId } = yield* this.#tabbed(page);
            const { windowId } = yield* Effect.promise(() => this.#browser.send('Browser.getWindowForTarget', { targetId }));
            const session = yield* this.#inspected(page);
            yield* Effect.promise(() => session.send('ServiceWorker.startWorker', { scopeURL: `chrome-extension://${this.#id}/` }));
            const tabId = yield* Effect.promise(() => this.worker.evaluate((query) => browser.tabs.query(query).then(([tab]) => tab?.id ?? browser.tabs.TAB_ID_NONE), { active: true, windowId }));
            return yield* Effect.all({ badge: Effect.promise(() => this.worker.evaluate((details) => browser.action.getBadgeText(details), { tabId })), title: Effect.promise(() => this.worker.evaluate((details) => browser.action.getTitle(details), { tabId })) });
        }).pipe(Effect.scoped, Effect.runPromise);
    }
    stop(page: Page) {
        return Effect.gen({ self: this }, function* () {
            const session = yield* this.#inspected(page);
            yield* Effect.promise(() => session.send('ServiceWorker.stopAllWorkers'));
            yield* this.#targets('service_worker').pipe(
                Effect.filterOrFail(
                    (running) => !running.some(({ url }) => url === this.worker.url()),
                    (running) => new Cause.UnknownError(running, `The service worker of ${this.#id} still runs after stopAllWorkers`),
                ),
            );
        }).pipe(Effect.scoped, Effect.runPromise);
    }
    evaluate(page: Page, expression: string) {
        return Effect.gen({ self: this }, function* () {
            const session = yield* this.#cdp(page);
            const worlds: { readonly id: number; readonly origin: string }[] = [];
            session.on('Runtime.executionContextCreated', ({ context }) => {
                worlds.push(context);
            });
            yield* Effect.promise(() => session.send('Runtime.enable'));
            const { id } = yield* Array.findLast(worlds, ({ origin }) => origin === `chrome-extension://${this.#id}`).pipe(Effect.fromOption(() => new Cause.UnknownError(worlds, `${page.url()} holds no isolated world of ${this.#id}, which the extension's first script injection into the page creates`)));
            const { result, exceptionDetails } = yield* Effect.promise(() => session.send('Runtime.evaluate', { contextId: id, expression, returnByValue: true, awaitPromise: true }));
            return yield* UndefinedOr.match(exceptionDetails, { onUndefined: () => Effect.succeed<unknown>(result.value), onDefined: (thrown) => Effect.fail(new Cause.UnknownError(thrown, `${expression} throws in the isolated world of ${this.#id}: ${thrown.text}`)) });
        }).pipe(Effect.scoped, Effect.runPromise);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Extension };
