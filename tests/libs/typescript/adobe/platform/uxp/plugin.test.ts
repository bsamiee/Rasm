import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { layerWebSocketConstructor } from '@effect/platform-node/NodeSocket';
import { assert, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Containment } from '@rasm/object-model/containment';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Peer } from '@rasm/rpc/transport/peer';
import { UxpHostFixture } from '@rasm/testing/adobe/uxp-host';
import { UxpHost } from '@rasm/uxp/host';
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import fs from 'adobe:fs';
import uxp from 'adobe:uxp';
import { Array, Cause, Context, Deferred, Effect, flow, Layer, Option, Path, Schema, type Scope, Stream, Struct } from 'effect';
import { HttpRouter, HttpServer, Url } from 'effect/http';
import { NetAddress } from 'effect/net';
import { RpcSerialization } from 'effect/rpc';
import { Socket } from 'effect/socket';
import sharp from 'sharp';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ORIGIN = 'http://suite.test';

// --- [MODELS] --------------------------------------------------------------------------

const native = vi.hoisted(() => ({
    applicationPath: '/Applications/Adobe Photoshop 2026/Adobe Photoshop.app',
    stat: vi.fn<(path: string) => unknown>(),
    read: vi.fn<(path: string) => Uint8Array>(),
    manifest: vi.fn<() => string>(),
    setup: vi.fn<(handlers: { readonly plugin: { readonly create: () => Promise<void> } }) => void>(),
    create: vi.fn<(name: string, options: { readonly overwrite: boolean }) => Promise<{ readonly nativePath: string; readonly delete: () => Promise<void> }>>(),
}));
const encodeIdentity = Schema.encodeEffect(UxpManifest.Identity);

// --- [OPERATIONS] ----------------------------------------------------------------------

const hostLayer = Layer.merge(Layer.succeed(UxpHost, { fs, uxp }), Path.layer);
const stat = (configure: (mock: typeof native.stat) => void) =>
    Effect.acquireRelease(
        Effect.sync(() => configure(native.stat)),
        () =>
            Effect.sync(() => {
                native.stat.mockReset();
            }),
    );
const renderStorage = () =>
    Effect.acquireRelease(
        Effect.sync(() => {
            const files = new Map<string, Uint8Array>();
            native.create.mockImplementation((name, options) => {
                assert.isTrue(options.overwrite);
                const nativePath = `/fixture/temp/${name}`;
                files.set(nativePath, new Uint8Array());
                return Promise.resolve({
                    nativePath,
                    delete: () => {
                        files.delete(nativePath);
                        return Promise.resolve();
                    },
                });
            });
            native.read.mockImplementation((path) => {
                const stored = files.get(path);
                assert.isDefined(stored);
                return stored;
            });
            native.stat.mockImplementation((path) => {
                assert.isTrue(files.has(path));
                return {};
            });
            return files;
        }),
        () =>
            Effect.sync(() => {
                native.stat.mockReset();
                native.read.mockReset();
                native.create.mockReset();
            }),
    );
const linked = Peer.listen(UxpPeer.group(UxpPeer.Evaluate.merge(InterfaceDescription.Rpcs)), UxpPeer.listener(ORIGIN)).pipe(Effect.provide(RpcSerialization.layerJson));
const firstClient = (links: Effect.Success<typeof linked>) => links.peers.pipe(Effect.flatMap(flow(Array.head, Effect.fromOption)), Effect.map(Struct.get('client')));
const dialed = Effect.fnUntraced(function* (dialogs: (host: { level: string }) => Effect.Effect<unknown, ObjectModelError, Scope.Scope>, ended: Stream.Stream<never, ObjectModelError>) {
    const [ready, fixture] = yield* Effect.all([Deferred.make<Effect.Success<typeof linked>>(), UxpHostFixture.makePeerHost()]);
    const { host, observe, seen } = fixture;
    const routes = Effect.flatMap(linked, (listened) => Deferred.succeed(ready, listened)).pipe(Layer.effectDiscard);
    const { address } = yield* HttpRouter.serve(routes, { disableLogger: true, disableListenLog: true }).pipe(Layer.provideMerge(layerTest), Layer.build, Effect.map(Context.get(HttpServer.HttpServer)));
    assertTrue(NetAddress.isInetAddress(address), 'UXP peer listener must bind to IP address');
    const links = yield* Deferred.await(ready);
    const sockets = Effect.map(Socket.WebSocketConstructor, (make) => (url: string) => make(Url.setHost(new URL(url), `127.0.0.1:${address.port}`).href, { headers: { origin: ORIGIN } })).pipe(Layer.effect(Socket.WebSocketConstructor), Layer.provide(layerWebSocketConstructor));
    const described = InterfaceDescription.serve({
        describe: () => Effect.map(observe, (level) => InterfaceDescription.make({ containers: [], pointer: { tool: level } })),
        operate: () => Effect.void,
        pointer: observe.pipe(
            Effect.map((tool) => ({ tool })),
            Stream.fromEffect,
        ),
    });
    const created = yield* Deferred.make<void>();
    const identity = yield* encodeIdentity({ id: 'app.rasm.suite', host: { app: 'ID' }, requiredPermissions: { network: { domains: ['https://example.com', 'ws://localhost:7490'] } } });
    const callbacks = new EventTarget();
    yield* UxpHostFixture.stubGlobals({ addEventListener: callbacks.addEventListener.bind(callbacks), removeEventListener: callbacks.removeEventListener.bind(callbacks) });
    yield* Effect.acquireRelease(
        Effect.sync(() => {
            native.manifest.mockReturnValue(identity);
            native.setup.mockImplementation(({ plugin }) => {
                Deferred.doneUnsafe(created, Effect.promise(plugin.create));
            });
        }),
        () =>
            Effect.sync(() => {
                native.manifest.mockReset();
                native.setup.mockReset();
            }),
    );
    yield* UxpPlugin.serve({
        layer: sockets,
        connect: (manifest) =>
            UxpPeer.connect(manifest, {
                application: Effect.succeed('Suite Host'),
                group: UxpPeer.Evaluate.merge(InterfaceDescription.Rpcs),
                handlers: Layer.merge(
                    UxpPeer.Evaluate.layer(() => Effect.asSome(observe)),
                    described.handlers,
                ),
                events: Stream.mergeAll([described.pointer, ended], { concurrency: 'unbounded' }),
                dialogs: dialogs(host),
            }),
    }).pipe(Effect.forkScoped);
    yield* Deferred.await(created).pipe(Effect.timeout('20 seconds'));
    yield* links.changes.pipe(Stream.filter(Array.isReadonlyArrayNonEmpty), Stream.runHead, Effect.timeoutOrElse({ duration: '20 seconds', orElse: () => new Cause.TimeoutError(`suite plugin linked to no listener on port ${address.port} within 20 seconds`) }));
    return { links, host, seen };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

vi.mock<unknown>(import('adobe:uxp'), () => ({ default: { host: { applicationPath: native.applicationPath }, storage: { localFileSystem: { getTemporaryFolder: () => Promise.resolve({ nativePath: '/fixture/temp', createFile: native.create }) } } }, entrypoints: { setup: native.setup } }));
vi.mock<unknown>(import('adobe:fs'), () => ({ default: { lstatSync: native.stat, readFileSync: (path: string, encoding?: string) => (encoding === undefined ? native.read(path) : native.manifest()) } }));

it.effect('names the body line an error was built on when the body read its stack before throwing', () =>
    Effect.gen(function* () {
        const failed = yield* Effect.flip(UxpHost.execute(new Containment({}, {}), "(function body() {\n    const first = 1;\n    const error = new Error('early ' + first);\n    void error.stack;\n    throw error;\n})"));
        assert.instanceOf(failed, ObjectModelError);
        assert.deepStrictEqual([failed.reason, failed.subject], [{ _tag: 'Thrown', line: Option.some(3) }, 'early 1']);
    }),
);

it.effect(
    'decodes the host module require resolves by name through the given schema, and refuses a name it resolves none for',
    Effect.fnUntraced(function* () {
        yield* UxpHostFixture.stubHostRequire({ indesign: { app: { version: '21.2' } } });
        const [loaded, refused] = yield* Effect.all([UxpHost.require('indesign', Schema.Struct({ app: Schema.Struct({ version: Schema.String }) })), Effect.flip(UxpHost.require('photoshop', Schema.String))]);
        assert.instanceOf(refused, ObjectModelError);
        assert.deepStrictEqual([loaded, refused.reason, refused.subject], [{ app: { version: '21.2' } }, { _tag: 'Refused' }, "require('photoshop')"]);
    }),
);

it.effect('streams the arguments of each host listener call and removes the listener it added once the stream ends', () =>
    Effect.gen(function* () {
        const added = new Set<(...args: readonly [number, string]) => void>();
        const heard = yield* UxpHost.listen<readonly [number, string]>('suite updates', {
            add: (listener) => {
                added.add(listener);
                listener(3, 'three');
                listener(5, 'five');
            },
            remove: (listener) => added.delete(listener),
        }).pipe(Stream.take(2), Stream.runCollect);
        assert.deepStrictEqual(
            [heard, added.size],
            [
                [
                    [3, 'three'],
                    [5, 'five'],
                ],
                0,
            ],
        );
    }),
);

it.effect('answers alert with undefined, confirm with false, and prompt with null inside an evaluated body, reaching no host dialog', () =>
    UxpHostFixture.stubGlobals(UxpHostFixture.dialogTraps()).pipe(
        Effect.andThen(UxpHost.execute(new Containment({}, {}), UxpPeer.Evaluate.wrapBody("return Number(alert('saved') === undefined) + Number(confirm('replace?')) * 2 + Number(prompt('name', 'untitled') === null) * 4;", false))),
        Effect.map((result) => assert.deepStrictEqual(result, Option.some(5))),
    ),
);

it.each([
    { stated: 'file:///Applications/Example.app/Contents/MacOS/Example', expected: 'file:///Applications/Example.app/' },
    { stated: new URL('file:///opt/Adobe/Photoshop'), expected: 'file:///opt/Adobe/Photoshop/' },
])('normalizes an application entry URL $stated to its bundle root', ({ stated, expected }) => {
    const entry = Schema.decodeSync(UxpHost.Application)({ isEntry: true, url: stated });
    assert.strictEqual(entry.url.href, expected);
});

it.effect(
    'expresses the host application path as an escaped directory file URL',
    Effect.fnUntraced(function* () {
        const application = yield* UxpHost.application.pipe(Effect.provide(hostLayer));
        assert.strictEqual(application.href, 'file:///Applications/Adobe%20Photoshop%202026/Adobe%20Photoshop.app/');
    }),
);

it.effect(
    'answers the UXP missing-file error code -2 as an absent path',
    Effect.fnUntraced(function* () {
        yield* stat((mock) => {
            mock.mockThrow(-2);
        });
        assert.isFalse(yield* UxpHost.exists(native.applicationPath).pipe(Effect.provide(hostLayer)));
    }),
);

it.effect(
    'a non-missing stat failure remains a refused operation',
    Effect.fnUntraced(function* () {
        const denied = new Error('permission denied');
        yield* stat((mock) => {
            mock.mockThrow(denied);
        });
        const failure = yield* Effect.flip(UxpHost.exists(native.applicationPath).pipe(Effect.provide(hostLayer)));
        assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Refused' }, `stat of ${native.applicationPath}`]);
        assert.strictEqual(failure.cause, denied);
    }),
);

it.effect(
    'rejects evaluated code that is not a callable script and restores the stack hook',
    Effect.fnUntraced(function* () {
        const original: unknown = Reflect.get(Error, 'prepareStackTrace');
        const invalid = yield* Effect.flip(UxpHost.evaluate({}, '42').pipe(Effect.scoped));
        assert.deepStrictEqual([invalid.reason, invalid.subject, Reflect.get(Error, 'prepareStackTrace')], [{ _tag: 'Invalid' }, 'code evaluates to number, not a body function', original]);
    }),
);

it.effect(
    'runs an async body under the step wrapper, resolves object specifiers, and encodes undefined fields and non-finite numbers',
    Effect.fnUntraced(function* () {
        const root = { document: { title: 'Plan' } };
        const result = yield* UxpHost.execute(new Containment(root, {}), "(async function () { return { title: resolve('/document').title, pages: [undefined, Infinity], missing: undefined }; })", (run) => UxpHost.preserve(root.document, { title: 'During' }).pipe(Effect.andThen(run), Effect.scoped));
        assert.deepStrictEqual(result, Option.some({ title: 'During', pages: [null, null] }));
        assert.strictEqual(root.document.title, 'Plan');
    }),
);

it.effect(
    'encodes an object resolved from containment as a portable reference',
    Effect.fnUntraced(function* () {
        const root = { document: { typename: 'Document', name: 'Plan' } };
        const containment = new Containment(root, { document: Containment.kind({ property: (owner: typeof root) => owner.document }) });
        const result = yield* UxpHost.execute(containment, "(function () { return resolve('/document'); })");
        assert.deepStrictEqual(result, Option.some({ type: 'Document', specifier: '/document', name: 'Plan', valid: true }));
    }),
);

it.effect(
    'refuses a circular script result at its encoding boundary',
    Effect.fnUntraced(function* () {
        const failure = yield* Effect.flip(UxpHost.execute(new Containment({}, {}), '(function () { const self = {}; self.link = self; return self; })'));
        assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Refused' }, 'result']);
        assert.instanceOf(failure.cause, TypeError);
    }),
);

it.effect(
    'reports the source line when an asynchronous script rejects',
    Effect.fnUntraced(function* () {
        const failure = yield* Effect.flip(UxpHost.execute(new Containment({}, {}), "(async function body() {\n await Promise.resolve();\n throw new Error('late');\n})"));
        assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Thrown', line: Option.some(3) }, 'late']);
    }),
);

it.effect(
    'encodes a return of undefined as an absent result, not null',
    Effect.fnUntraced(function* () {
        const result = yield* UxpHost.execute(new Containment({}, {}), '(function () {})');
        assert.deepStrictEqual(result, Option.none());
    }),
);

it.effect(
    'restores replaced preferences at scope exit after a body fails',
    Effect.fnUntraced(function* () {
        const prefs = { level: 'interactive', visible: true };
        const failed = yield* Effect.flip(UxpHost.preserve(prefs, { level: 'silent' }).pipe(Effect.andThen(Effect.sync(() => assert.deepStrictEqual(prefs, { level: 'silent', visible: true }))), Effect.andThen(Effect.fail('cancelled')), Effect.scoped));
        assert.strictEqual(failed, 'cancelled');
        assert.deepStrictEqual(prefs, { level: 'interactive', visible: true });
    }),
);

it.effect(
    'rolls back preferences changed before a later setter refuses the replacement',
    Effect.fnUntraced(function* () {
        const prefs = {
            level: 'interactive',
            get visible() {
                return true;
            },
            set visible(next: boolean) {
                Option.liftPredicate(next, Boolean).pipe(Option.getOrThrowWith(() => new Error('locked')));
            },
        };
        const failed = yield* Effect.flip(UxpHost.preserve(prefs, { level: 'silent', visible: false }).pipe(Effect.scoped));
        assert.deepStrictEqual([failed.reason, failed.subject], [{ _tag: 'Refused' }, 'properties level, visible']);
        assert.strictEqual(prefs.level, 'interactive');
    }),
);

it.live(
    'returns the bytes and dimensions of a written render, deleting the temporary file',
    Effect.fnUntraced(function* () {
        const files = yield* renderStorage();
        const image = yield* Effect.promise(() =>
            sharp({ create: { width: 5, height: 3, channels: 4, background: { r: 34, g: 56, b: 78, alpha: 1 } } })
                .png()
                .toBuffer(),
        );
        const rendered = yield* UxpHost.renderFile((file) =>
            Effect.sync(() => {
                assert.match(file.nativePath, /^\/fixture\/temp\/render-.+\.png$/v);
                files.set(file.nativePath, image);
            }),
        ).pipe(Effect.provide(hostLayer));
        assert.deepStrictEqual(rendered, { image: new Uint8Array(image), width: 5, height: 3 });
        assert.strictEqual(files.size, 0);
    }),
);

it.effect(
    'deletes a temporary render even when the caller cannot write it',
    Effect.fnUntraced(function* () {
        const files = yield* renderStorage();
        const failure = yield* Effect.flip(
            UxpHost.renderFile((file) => {
                assert.isTrue(files.has(file.nativePath));
                return Effect.fail('cancelled');
            }).pipe(Effect.provide(hostLayer)),
        );
        assert.strictEqual(failure, 'cancelled');
        assert.strictEqual(files.size, 0);
    }),
);

it.each([
    { actual: 'Photoshop Beta', expected: false },
    { actual: new URL('file:///Applications/Photoshop.app/'), expected: true },
])('matches an application by its exact name or bundle URL: $actual', ({ actual, expected }) => {
    assert.strictEqual(UxpPeer.runsIn({ url: new URL('file:///Applications/Photoshop.app/'), name: 'Photoshop' })({ application: actual }), expected);
});

it('keys each peer apart by its application and plugin', () => {
    const photoshop = new URL('file:///Applications/Photoshop.app/');
    const keys = [
        UxpPeer.make({ application: photoshop, plugin: 'app.fixture' }),
        UxpPeer.make({ application: photoshop, plugin: 'app.other' }),
        UxpPeer.make({ application: new URL('file:///Applications/InDesign.app/'), plugin: 'app.fixture' }),
        UxpPeer.make({ application: 'Photoshop', plugin: 'app.fixture' }),
    ].map(UxpPeer.listener().key);
    assert.strictEqual(new Set(keys).size, keys.length);
});

it.each([
    { body: '\n   \nconst title = "Plan";\nreturn title;', label: 'Run const title = "Plan";' },
    { body: '\n \t', label: 'Run script' },
])('labels a script by its first nonblank line: $label', ({ body, label }) => {
    assert.strictEqual(UxpPeer.Evaluate.formatLabel(body), label);
});

it.live(
    'holds the host dialog suppression over each evaluate and describe it serves and restores the host level after each, the events subscription holding none',
    Effect.fnUntraced(function* () {
        const { links, host, seen } = yield* dialed((held) => UxpHost.preserve(held, { level: 'suppressed' }), Stream.never);
        const client = yield* firstClient(links);
        const evaluated = yield* client.evaluate({ code: 'unused', label: 'Run probe' });
        const between = host.level;
        const described = yield* client.describe({});
        const event = yield* client.events().pipe(Stream.runHead, Effect.timeout('5 seconds'));
        assert.deepStrictEqual(evaluated, { result: Option.some('suppressed') });
        assert.deepStrictEqual(described.pointer, { tool: 'suppressed' });
        assert.deepStrictEqual(event, Option.some({ name: 'pointer', target: Option.none(), detail: Option.some({ tool: 'interactive' }) }));
        assert.deepStrictEqual([between, yield* seen, host.level, Array.map(yield* links.peers, Struct.get('requests'))], ['interactive', ['suppressed', 'suppressed', 'interactive'], 'interactive', [new Set(['events', 'evaluate', 'describe', 'operate'])]]);
    }),
);

it.live(
    'fails evaluate and describe with ObjectModelError of refused dialog suppression, decoded by listening side, and runs no handler',
    Effect.fnUntraced(function* () {
        const refusal = ObjectModelError.refused('preferences level')();
        const { links, seen } = yield* dialed(() => refusal, Stream.never);
        const client = yield* firstClient(links);
        const [evaluated, described] = yield* Effect.all([Effect.flip(client.evaluate({ code: 'unused', label: 'Run probe' })), Effect.flip(client.describe({}))]);
        assert.instanceOf(evaluated, ObjectModelError);
        assert.deepStrictEqual([evaluated.message, described.message, yield* seen], [refusal.message, refusal.message, []]);
    }),
);

it.live(
    'fails events subscription with failure of host event stream, listening side reading its message',
    Effect.fnUntraced(function* () {
        const refusal = ObjectModelError.refused('theme updates')();
        const { links } = yield* dialed(() => Effect.void, Stream.fail(refusal));
        const client = yield* firstClient(links);
        const failed = yield* client.events().pipe(Stream.runDrain, Effect.flip, Effect.timeoutOrElse({ duration: '20 seconds', orElse: () => new Cause.TimeoutError('events subscription ended with no failure within 20 seconds') }));
        assert.strictEqual(failed.message, refusal.message);
    }),
);
