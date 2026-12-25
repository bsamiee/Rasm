import { Array, Effect, Formatter } from 'effect';
import type { BrowserContext, CDPSession, Page, Worker } from 'playwright-core';
import { ExtensionError } from '#/errors';
import { UnpackedCalls } from '#/unpacked';

// --- [TYPES] ---------------------------------------------------------------------------

class ServiceWorkers {
    readonly #session: CDPSession;
    readonly #versions = new Map<string, { readonly scriptURL: string; readonly status: string; readonly runningStatus: string }>();
    readonly errors: Set<string>;

    private constructor(session: CDPSession, errors: Set<string>) {
        this.#session = session;
        this.errors = errors;
        session.on('ServiceWorker.workerVersionUpdated', ({ versions }) => {
            versions.forEach((version) => {
                this.#versions.set(version.versionId, version);
            });
        });
        session.on('ServiceWorker.workerErrorReported', ({ errorMessage }) => {
            this.errors.add(errorMessage.errorMessage);
        });
    }

    static observe(session: CDPSession, errors = new Set<string>()) {
        return Effect.sync(() => new ServiceWorkers(session, errors)).pipe(Effect.tap(() => ExtensionError.call('service workers', () => session.send('ServiceWorker.enable'))));
    }

    start(origin: string) {
        return ExtensionError.call(origin, () => this.#session.send('ServiceWorker.startWorker', { scopeURL: origin }));
    }

    stop(origin: string) {
        return Effect.suspend(() =>
            Effect.forEach(
                this.#versionsOf(origin).filter(([, { runningStatus }]) => runningStatus !== 'stopped'),
                ([versionId]) => ExtensionError.call(origin, () => this.#session.send('ServiceWorker.stopWorker', { versionId })),
                { concurrency: 'unbounded', discard: true },
            ),
        ).pipe(Effect.andThen(this.stopped(origin)));
    }

    stopped(origin: string) {
        return this.#waitUntil(() => this.#versionsOf(origin).every(([, { runningStatus }]) => runningStatus === 'stopped'));
    }

    retired(origin: string) {
        return this.#waitUntil(() => this.#versionsOf(origin).every(([, { status }]) => status === 'redundant'));
    }

    load<E, R>(context: BrowserContext, install: Effect.Effect<{ readonly id: string }, E, R>, previous?: Worker) {
        return Effect.gen({ self: this }, function* () {
            const knownVersionIds = new Set(this.#versions.keys());
            const { id } = yield* install;
            return { id, worker: yield* this.waitForActivation(context, id, { previous, knownVersionIds }) };
        });
    }

    waitForActivation(context: BrowserContext, id: string, { previous, knownVersionIds = new Set() }: { readonly previous: Worker | undefined; readonly knownVersionIds?: ReadonlySet<string> }) {
        return Effect.gen({ self: this }, function* () {
            const isNext = (candidate: Worker) => candidate !== previous && new URL(candidate.url()).host === id;
            const worker = yield* Effect.tryPromise({ try: (signal) => Promise.resolve(context.serviceWorkers().find(isNext) ?? context.waitForEvent('serviceworker', { predicate: isNext, signal, timeout: 0 })), catch: ExtensionError.from({ _tag: 'Unavailable' }, `service worker of ${id}`) });
            yield* this.#waitUntil(() => this.#versionsOf(`chrome-extension://${id}/`).some(([versionId, { status }]) => !knownVersionIds.has(versionId) && status === 'activated'));
            return worker;
        });
    }

    #versionsOf(origin: string) {
        return this.#versions
            .entries()
            .filter(([, { scriptURL }]) => scriptURL.startsWith(origin))
            .toArray();
    }

    #waitUntil(isReached: () => boolean) {
        return Effect.callback<void>((resume) => {
            const detach = Effect.sync(() => {
                this.#session.off('ServiceWorker.workerVersionUpdated', settle);
            });
            const settle = () => (isReached() ? resume(detach) : undefined);
            this.#session.on('ServiceWorker.workerVersionUpdated', settle);
            settle();
            return detach;
        });
    }
}

class UnpackedExtension {
    static readonly launch = { channel: 'chromium', args: ['--enable-unsafe-extension-debugging'], ignoreDefaultArgs: ['--disable-extensions'] };

    readonly #browser: CDPSession;
    readonly #context: BrowserContext;
    readonly #folder: string;
    readonly #serviceWorkers: ServiceWorkers;
    #worker: Worker;
    readonly id: string;

    private constructor({ browser, context, folder, serviceWorkers, worker, id }: { readonly browser: CDPSession; readonly context: BrowserContext; readonly folder: string; readonly serviceWorkers: ServiceWorkers; readonly worker: Worker; readonly id: string }) {
        this.#browser = browser;
        this.#context = context;
        this.#folder = folder;
        this.#serviceWorkers = serviceWorkers;
        this.#worker = worker;
        this.id = id;
    }

    get errors(): ReadonlySet<string> {
        return this.#serviceWorkers.errors;
    }

    get origin() {
        return `chrome-extension://${this.id}/`;
    }

    // --- [LIFECYCLE]

    static load(context: BrowserContext, folder: string) {
        return Effect.gen(function* () {
            const browser = yield* attachSession(context);
            const serviceWorkers = yield* Effect.flatMap(attachSession(context, context.pages().at(0)), ServiceWorkers.observe);
            const extension = yield* Effect.acquireRelease(
                serviceWorkers.load(
                    context,
                    ExtensionError.call(folder, () => browser.send('Extensions.loadUnpacked', { path: folder })),
                ),
                ({ id }) => ExtensionError.call(folder, () => browser.send('Extensions.uninstall', { id })).pipe(Effect.andThen(serviceWorkers.stopped(`chrome-extension://${id}/`)), Effect.ignore),
            );
            return new UnpackedExtension({ browser, context, folder, serviceWorkers, ...extension });
        });
    }

    reload({ enableInIncognito }: { readonly enableInIncognito: boolean }) {
        return this.#replace(ExtensionError.call(this.#folder, () => this.#browser.send('Extensions.loadUnpacked', { path: this.#folder, enableInIncognito })));
    }

    allowFileAccess(fileAccess: boolean) {
        const configure = Effect.gen({ self: this }, function* () {
            const settings = yield* Effect.acquireDisposable(ExtensionError.call(this.#folder, () => this.#context.newPage({ background: true })));
            yield* ExtensionError.call(this.#folder, () => settings.goto('chrome://extensions').then(() => settings.evaluate(`chrome.developerPrivate.updateExtensionConfiguration(${Formatter.formatJson({ extensionId: this.id, fileAccess })})`)));
            yield* this.#serviceWorkers.retired(this.origin);
            yield* ExtensionError.call(this.#folder, () => settings.evaluate(`chrome.management.setEnabled(${Formatter.formatJson(this.id)}, true)`));
            return this;
        }).pipe(Effect.scoped);
        return this.startWorker().pipe(
            Effect.flatMap((worker) => ExtensionError.call(this.#folder, () => worker.evaluate(UnpackedCalls.allowsFileAccess), { _tag: 'Unreadable' })),
            Effect.flatMap((isAllowed) => (isAllowed === fileAccess ? Effect.void : Effect.asVoid(this.#replace(configure)))),
        );
    }

    startWorker() {
        return Effect.suspend(() => Effect.as(this.#serviceWorkers.start(this.origin), this.#worker));
    }

    stopWorker() {
        return this.#serviceWorkers.stop(this.origin);
    }

    #replace<E, R>(load: Effect.Effect<{ readonly id: string }, E, R>) {
        return Effect.suspend(() => this.#serviceWorkers.load(this.#context, load, this.#worker)).pipe(
            Effect.map(({ worker }) => {
                this.#worker = worker;
                return worker;
            }),
        );
    }

    // --- [PAGES]

    openIncognito() {
        return Effect.gen({ self: this }, function* () {
            const worker = yield* this.reload({ enableInIncognito: true });
            const [page, isSplit] = yield* Effect.all(
                [Effect.tryPromise({ try: (signal) => this.#context.waitForEvent('page', { signal, timeout: 0 }), catch: ExtensionError.from({ _tag: 'Missing', expected: 'Incognito window' }, this.#folder) }), ExtensionError.call(this.#folder, () => worker.evaluate(UnpackedCalls.openIncognito))],
                { concurrency: 'unbounded' },
            );
            return { page, extension: isSplit ? yield* this.#attachSplit(page, worker) : this };
        });
    }

    setZoom(page: Page, factor: number) {
        return Effect.gen({ self: this }, function* () {
            const [windowId, worker] = yield* Effect.all([this.#raise(page), this.startWorker()]);
            const tabId = yield* ExtensionError.call(page.url(), () => worker.evaluate(UnpackedCalls.activeTab, windowId), { _tag: 'Unreadable' });
            const previous = yield* ExtensionError.call(page.url(), () => worker.evaluate(UnpackedCalls.readZoom, tabId), { _tag: 'Unreadable' });
            const ratio = yield* ExtensionError.call(page.url(), () => page.evaluate(UnpackedCalls.pixelRatio), { _tag: 'Unreadable' });
            yield* ExtensionError.call(page.url(), () => worker.evaluate(UnpackedCalls.setZoom, { tabId, factor }));
            yield* ExtensionError.call(page.url(), () => page.waitForFunction(UnpackedCalls.isDrawnAt, (ratio / previous) * factor));
        });
    }

    triggerAction(page: Page) {
        return Effect.gen({ self: this }, function* () {
            const windowId = yield* this.#raise(page);
            const { targetInfos } = yield* ExtensionError.call(page.url(), () => this.#browser.send('Target.getTargets', { filter: [{ type: 'tab' }] }));
            const { targetId } = yield* Effect.findFirst(
                targetInfos.filter(({ embedderData }) => Boolean(embedderData?.['tabActive'])),
                (tab) => ExtensionError.call(page.url(), () => this.#browser.send('Browser.getWindowForTarget', { targetId: tab.targetId })).pipe(Effect.map((tabWindow) => tabWindow.windowId === windowId)),
            ).pipe(Effect.flatMap(Effect.fromOption(ExtensionError.from({ _tag: 'Missing', expected: 'active tab' }, page.url()))));
            yield* ExtensionError.call(page.url(), () => this.#browser.send('Extensions.triggerAction', { id: this.id, targetId }));
        });
    }

    dispatchCommand(command: string, page: Page) {
        return Effect.all([this.#raise(page), this.startWorker()]).pipe(
            Effect.flatMap(([windowId, worker]) => ExtensionError.call(command, () => worker.evaluate(UnpackedCalls.dispatchCommand, { command, windowId }))),
            Effect.asVoid,
        );
    }

    openPopup(page: Page) {
        const isPopup = (candidate: Page) => candidate.waitForLoadState('load').then(() => candidate.url().startsWith(this.origin));
        return Effect.all([Effect.tryPromise({ try: (signal) => this.#context.waitForEvent('page', { predicate: isPopup, signal, timeout: 0 }), catch: ExtensionError.from({ _tag: 'Missing', expected: 'popup' }, page.url()) }), this.triggerAction(page)], { concurrency: 'unbounded' }).pipe(
            Effect.map(([popup]) => popup),
        );
    }

    readAction(page: Page) {
        return Effect.all([this.#raise(page), this.startWorker()]).pipe(Effect.flatMap(([windowId, worker]) => ExtensionError.call(page.url(), () => worker.evaluate(UnpackedCalls.readAction, windowId), { _tag: 'Unreadable' })));
    }

    evaluate(page: Page, expression: string) {
        return Effect.gen({ self: this }, function* () {
            const session = yield* attachSession(this.#context, page);
            const worlds = new Set<{ readonly id: number; readonly origin: string }>();
            session.on('Runtime.executionContextCreated', ({ context }) => {
                worlds.add(context);
            });
            yield* ExtensionError.call(page.url(), () => session.send('Runtime.enable'), { _tag: 'Unreadable' });
            const { id } = yield* Array.findLast(worlds, ({ origin }) => `${origin}/` === this.origin).pipe(Effect.fromOption(ExtensionError.from({ _tag: 'Missing', expected: 'isolated world, which the first script injection creates' }, page.url())));
            const { result, exceptionDetails } = yield* ExtensionError.call(page.url(), () => session.send('Runtime.evaluate', { contextId: id, expression, returnByValue: true, awaitPromise: true }), { _tag: 'Unreadable' });
            const value: unknown = Reflect.get(result, 'value');
            return exceptionDetails === undefined ? value : yield* ExtensionError.of({ _tag: 'Refused', detail: exceptionDetails.exception?.description ?? exceptionDetails.text }, expression, exceptionDetails);
        }).pipe(Effect.scoped);
    }

    #attachSplit(page: Page, previous: Worker) {
        return Effect.gen({ self: this }, function* () {
            const serviceWorkers = yield* Effect.flatMap(attachSession(this.#context, page), (session) => ServiceWorkers.observe(session, this.#serviceWorkers.errors));
            const worker = yield* serviceWorkers.waitForActivation(this.#context, this.id, { previous });
            return new UnpackedExtension({ browser: this.#browser, context: this.#context, folder: this.#folder, serviceWorkers, worker, id: this.id });
        });
    }

    #raise(page: Page) {
        return attachSession(this.#context, page).pipe(
            Effect.flatMap((session) => ExtensionError.call(page.url(), () => page.bringToFront().then(() => session.send('Browser.getWindowForTarget')))),
            Effect.map(({ windowId }) => windowId),
            Effect.scoped,
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const attachSession = (context: BrowserContext, page?: Page) =>
    Effect.acquireRelease(
        Effect.fromNullishOr(context.browser()).pipe(
            Effect.mapError(ExtensionError.from({ _tag: 'Unavailable' }, 'browser')),
            Effect.flatMap((browser) => ExtensionError.call(page?.url() ?? 'browser', () => (page === undefined ? browser.newBrowserCDPSession() : context.newCDPSession(page)))),
        ),
        (session) => Effect.ignoreCause(Effect.promise(() => session.detach())),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { UnpackedExtension };
