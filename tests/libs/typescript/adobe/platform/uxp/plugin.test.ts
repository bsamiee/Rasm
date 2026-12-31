import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertDefined } from '@effect/vitest/utils';
import { UxpHost } from '@rasm/uxp/host';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Cause, Context, Deferred, Effect, Fiber, Formatter, Layer, Logger, Option, Queue, type Record, Schema, Stream, Struct } from 'effect';
import { vi } from 'vitest';
import { fakeUxpRuntime } from '#/fake-uxp-runtime';

// --- [TYPES] ---------------------------------------------------------------------------

type Entrypoints = {
    readonly plugin: { readonly create: () => Promise<void> };
    readonly commands: Record.ReadonlyRecord<string, { readonly run: (...args: readonly unknown[]) => Promise<void>; readonly cancel: () => Promise<void> }>;
    readonly panels: Record.ReadonlyRecord<string, { readonly show: (root: unknown) => Promise<void>; readonly hide: () => Promise<void>; readonly menuItems: readonly unknown[]; readonly invokeMenu: (id: string) => Promise<void> }>;
};

class Greeting extends Context.Service<Greeting, string>()('@rasm/test-uxp/plugin.test/Greeting') {}

// --- [FIXTURES] ------------------------------------------------------------------------

class Root {
    readonly style: { color?: string } = {};
}

const MANIFEST = Formatter.formatJson({ id: 'app.rasm.suite', host: { app: 'PS' } });
const greetingLayer = Layer.succeed(Greeting, 'salaam');

const servePlugin = Effect.fnUntraced(function* <E>(services: Layer.Layer<Greeting, E>, options: Parameters<typeof UxpPlugin.serve<Greeting, E, string>>[1]) {
    const { setup } = yield* fakeUxpRuntime({ plugin: { 'manifest.json': MANIFEST } });
    const [registration, logs] = yield* Effect.all([Deferred.make<Entrypoints>(), Queue.unbounded<string>()]);
    const callbacks = new EventTarget();
    const page = new EventTarget();
    const themes = new Set<(theme: string) => void>();
    vi.stubGlobal('addEventListener', callbacks.addEventListener.bind(callbacks));
    vi.stubGlobal('removeEventListener', callbacks.removeEventListener.bind(callbacks));
    vi.stubGlobal('HTMLElement', Root);
    vi.stubGlobal('document', Object.assign(page, { theme: { getCurrent: () => 'dark', onUpdated: { addListener: (listener: (theme: string) => void) => themes.add(listener), removeListener: (listener: (theme: string) => void) => themes.delete(listener) } } }));
    setup.mockImplementation((entrypoints) => {
        Deferred.doneUnsafe(registration, Schema.decodeUnknownEffect(Schema.declare((value): value is Entrypoints => typeof value === 'object'))(entrypoints).pipe(Effect.orDie));
    });
    yield* UxpPlugin.serve(services, options).pipe(Effect.provide(Logger.layer([Logger.make(({ cause }) => Queue.offerUnsafe(logs, Cause.pretty(cause)))])), Effect.forkScoped);
    return { entrypoints: yield* Deferred.await(registration), logs, themes, events: callbacks, page };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('UxpPlugin.serve', (suite) => {
    suite.effect(
        'runs a command over the services of its layer and its manifest, and rejects and logs the failure of one',
        Effect.fnUntraced(function* () {
            const greetings = yield* Deferred.make<readonly string[]>();
            const { entrypoints, logs } = yield* servePlugin(greetingLayer, {
                commands: {
                    greet: Effect.all([Greeting, UxpPlugin]).pipe(
                        Effect.flatMap(([greeting, { id }]) => Deferred.succeed(greetings, [greeting, id])),
                        Effect.asVoid,
                    ),
                    fail: Effect.fail('no selection'),
                },
            });
            yield* Effect.promise(() => entrypoints.plugin.create());
            yield* Effect.promise(() => entrypoints.commands['greet']?.run() ?? Promise.reject(new Error('greet is not registered')));
            assert.deepStrictEqual(yield* Deferred.await(greetings), ['salaam', 'app.rasm.suite']);
            const failure = yield* Effect.flip(Effect.tryPromise({ try: () => entrypoints.commands['fail']?.run() ?? Promise.resolve(), catch: String }));
            assert.include(failure, 'no selection');
            assert.include(yield* Queue.take(logs), 'no selection');
        }),
    );

    suite.effect(
        'hands a command what the host and another plug-in pass to it',
        Effect.fnUntraced(function* () {
            const commandArgs = yield* Deferred.make<readonly unknown[]>();
            const { entrypoints } = yield* servePlugin(greetingLayer, { commands: { place: (...args) => Effect.asVoid(Deferred.succeed(commandArgs, args)) } });
            const context = { data: ['logo.svg'] };
            yield* Effect.promise(() => entrypoints.commands['place']?.run(context, 'logo.svg', 2) ?? Promise.resolve());
            assert.deepStrictEqual(yield* Deferred.await(commandArgs), [context, 'logo.svg', 2]);
        }),
    );

    suite.effect(
        'registers its entry points before the main script returns, as a host waits no longer for them',
        Effect.fnUntraced(function* () {
            const { setup } = yield* fakeUxpRuntime({ plugin: { 'manifest.json': MANIFEST } });
            yield* Effect.forkScoped(UxpPlugin.serve(greetingLayer, { commands: { reset: Effect.void } }), { startImmediately: true });
            assert.lengthOf(setup.mock.calls, 1);
        }),
    );

    suite.effect(
        'cancels a running command, ending it with its finalizers',
        Effect.fnUntraced(function* () {
            const [start, completion] = yield* Effect.all([Deferred.make<void>(), Deferred.make<string>()]);
            const { entrypoints } = yield* servePlugin(greetingLayer, { commands: { wait: Deferred.succeed(start, undefined).pipe(Effect.andThen(Effect.never), Effect.ensuring(Deferred.succeed(completion, 'finalized'))) } });
            const running = yield* Effect.forkChild(Effect.exit(Effect.promise(() => entrypoints.commands['wait']?.run() ?? Promise.resolve())), { startImmediately: true });
            yield* Deferred.await(start);
            yield* Effect.promise(() => entrypoints.commands['wait']?.cancel() ?? Promise.resolve());
            assert.strictEqual(yield* Deferred.await(completion), 'finalized');
            assert.isTrue((yield* Fiber.join(running))._tag === 'Failure');
        }),
    );

    suite.effect(
        'keeps what a panel acquires until it is hidden, and finalizes it before the panel shows again',
        Effect.fnUntraced(function* () {
            const events = yield* Queue.unbounded<string>();
            const { entrypoints } = yield* servePlugin(greetingLayer, { panels: { layers: () => Effect.asVoid(Effect.acquireRelease(Queue.offer(events, 'acquired'), () => Queue.offer(events, 'released'))) } });
            const panel = yield* Effect.fromNullishOr(entrypoints.panels['layers']);
            yield* Effect.promise(() => panel.show(new Root()));
            assert.strictEqual(yield* Queue.take(events), 'acquired');
            yield* Effect.promise(() => panel.show(new Root()));
            assert.deepStrictEqual([yield* Queue.take(events), yield* Queue.take(events)], ['released', 'acquired']);
            yield* Effect.promise(() => panel.hide());
            assert.strictEqual(yield* Queue.take(events), 'released');
        }),
    );

    suite.effect(
        'rests the work of a panel the host hides with no call of hide, and starts it again when shown',
        Effect.fnUntraced(function* () {
            const events = yield* Queue.unbounded<string>();
            const work = Stream.scoped(Stream.fromEffect(Effect.acquireRelease(Queue.offer(events, 'working'), () => Queue.offer(events, 'resting')))).pipe(Stream.concat(Stream.never));
            const { entrypoints, page } = yield* servePlugin(greetingLayer, {
                panels: {
                    layers: () =>
                        UxpPlugin.visible.pipe(
                            Stream.switchMap((isVisible) => (isVisible ? work : Stream.empty)),
                            Stream.runDrain,
                        ),
                },
            });
            const send = (commandId: string) => {
                page.dispatchEvent(Object.assign(new Event('uxpcommand'), { commandId }));
            };
            yield* Effect.promise(() => entrypoints.panels['layers']?.show(new Root()) ?? Promise.resolve());
            assert.strictEqual(yield* Queue.take(events), 'working');
            ['uxpshowpanel', 'selectAll', 'uxphidepanel'].forEach(send);
            assert.strictEqual(yield* Queue.take(events), 'resting');
            send('uxpshowpanel');
            assert.deepStrictEqual([yield* Queue.take(events), yield* Queue.poll(events)], ['working', Option.none()]);
        }),
    );

    suite.effect(
        'runs what a host calls back for in the scope of its panel, logs the failure of one, and ends the rest when the panel is hidden',
        Effect.fnUntraced(function* () {
            const [callbacks, running, completion] = yield* Effect.all([Deferred.make<(work: Effect.Effect<unknown, string>) => void>(), Deferred.make<void>(), Deferred.make<string>()]);
            const { entrypoints, logs } = yield* servePlugin(greetingLayer, {
                panels: {
                    layers: () =>
                        UxpPlugin.makeRuntime<never>().pipe(
                            Effect.flatMap((run) => Deferred.succeed(callbacks, run)),
                            Effect.asVoid,
                        ),
                },
            });
            const panel = yield* Effect.fromNullishOr(entrypoints.panels['layers']);
            yield* Effect.promise(() => panel.show(new Root()));
            const run = yield* Deferred.await(callbacks);
            run(Effect.fail('no layer under the pointer'));
            assert.include(yield* Queue.take(logs), 'no layer under the pointer');
            run(
                Deferred.succeed(running, undefined).pipe(
                    Effect.andThen(Effect.never),
                    Effect.onInterrupt(() => Deferred.succeed(completion, 'interrupted')),
                ),
            );
            yield* Deferred.await(running);
            yield* Effect.promise(() => panel.hide());
            assert.deepStrictEqual([yield* Deferred.await(completion), yield* Queue.poll(logs)], ['interrupted', Option.none()]);
        }),
    );

    suite.effect(
        'colors a panel for the theme of the host, and again when the theme changes',
        Effect.fnUntraced(function* () {
            const { entrypoints, themes } = yield* servePlugin(greetingLayer, { panels: { layers: () => Effect.void } });
            const root = new Root();
            yield* Effect.promise(() => entrypoints.panels['layers']?.show(root) ?? Promise.resolve());
            yield* Effect.promise(() => vi.waitUntil(() => themes.size === 1 && root.style.color !== undefined));
            assert.strictEqual(root.style.color, 'rgba(255, 255, 255, 0.8)');
            themes.forEach((listener) => listener('lightest'));
            yield* Effect.promise(() => vi.waitUntil(() => root.style.color !== 'rgba(255, 255, 255, 0.8)'));
            assert.strictEqual(root.style.color, 'rgba(0, 0, 0, 0.8)');
        }),
    );

    suite.effect(
        'states the menu of a panel as the host reads it, and runs the item chosen, one of a submenu included',
        Effect.fnUntraced(function* () {
            const invocations = yield* Queue.unbounded<string>();
            const menu = [{ id: 'reload', label: 'Reload', run: Effect.asVoid(Queue.offer(invocations, 'reload')) }, '-', { id: 'units', label: 'Units', submenu: [{ id: 'mm', label: 'Millimeters', checked: true, run: Effect.asVoid(Queue.offer(invocations, 'mm')) }] }] as const;
            const { entrypoints } = yield* servePlugin(greetingLayer, { panels: { layers: { show: () => Effect.void, menu } } });
            const panel = yield* Effect.fromNullishOr(entrypoints.panels['layers']);
            assert.deepStrictEqual(panel.menuItems, [{ id: 'reload', label: 'Reload', enabled: true, checked: false }, '-', { id: 'units', label: 'Units', enabled: true, checked: false, submenu: [{ id: 'mm', label: 'Millimeters', enabled: true, checked: true }] }]);
            yield* Effect.promise(() =>
                panel
                    .invokeMenu('mm')
                    .then(() => panel.invokeMenu('units'))
                    .then(() => panel.invokeMenu('reload')),
            );
            assert.deepStrictEqual([yield* Queue.take(invocations), yield* Queue.take(invocations), yield* Queue.poll(invocations)], ['mm', 'reload', Option.none()]);
        }),
    );

    suite.effect.each([
        { left: 'a promise rejected', event: Object.assign(new Event('unhandledrejection'), { reason: new Error('late') }) },
        { left: 'an exception uncaught', event: Object.assign(new Event('error'), { error: new Error('late') }) },
    ])(
        'logs $left by a plug-in, which the host reports as an event alone',
        Effect.fnUntraced(function* ({ event }) {
            const { entrypoints, events, logs } = yield* servePlugin(greetingLayer, {});
            yield* Effect.promise(() => entrypoints.plugin.create());
            events.dispatchEvent(event);
            assert.include(yield* Queue.take(logs), 'late');
        }),
    );

    suite.effect(
        'lists the plug-ins of the host, shows a panel of one and runs its command with arguments, and refuses what the host turns down',
        Effect.fnUntraced(function* () {
            const recordCall = vi.fn<(...args: readonly unknown[]) => void>();

            class Installed {
                readonly enabled: boolean;
                readonly id: string;
                readonly manifest = {};
                readonly name = 'Responder';
                readonly version = '1.2.0';

                constructor(id: string, enabled: boolean) {
                    this.id = id;
                    this.enabled = enabled;
                }

                invokeCommand(command: string, ...args: readonly unknown[]) {
                    recordCall(this.id, command, ...args);
                    return command === 'place' ? Promise.resolve() : Promise.reject(new Error(`no command ${command}`));
                }

                showPanel(panel: string) {
                    recordCall(this.id, panel);
                    return Promise.resolve(panel === 'tones' ? undefined : `no panel ${panel}`);
                }
            }

            yield* fakeUxpRuntime({ members: { pluginManager: { plugins: new Set([new Installed('com.other.tones', true), new Installed('com.other.idle', false)]) } } });
            const plugins = yield* UxpPlugin.installed.pipe(Effect.provide(UxpHost.layer));
            assert.deepStrictEqual(plugins.map(Struct.pick(['id', 'name', 'version', 'enabled'])), [
                { id: 'com.other.tones', name: 'Responder', version: '1.2.0', enabled: true },
                { id: 'com.other.idle', name: 'Responder', version: '1.2.0', enabled: false },
            ]);
            const [tones] = plugins;
            assertDefined(tones);
            yield* Effect.all([tones.showPanel('tones'), tones.invokeCommand('place', 'logo.svg', 2)]);
            const refusals = yield* Effect.all([Effect.flip(tones.showPanel('absent')), Effect.flip(tones.invokeCommand('absent'))]);
            assert.deepStrictEqual(
                refusals.map(({ reason, subject, cause }) => [reason._tag, subject, Formatter.format(cause).includes('absent')]),
                [
                    ['Refused', 'absent of com.other.tones', true],
                    ['Refused', 'absent of com.other.tones', true],
                ],
            );
            assert.deepStrictEqual(recordCall.mock.calls, [
                ['com.other.tones', 'tones'],
                ['com.other.tones', 'place', 'logo.svg', 2],
                ['com.other.tones', 'absent'],
                ['com.other.tones', 'absent'],
            ]);
        }),
    );

    suite.effect(
        'rejects the creation of a plug-in whose services fail to build, and logs why',
        Effect.fnUntraced(function* () {
            const { entrypoints, logs } = yield* servePlugin(Layer.effect(Greeting, Effect.fail('host module missing')), {});
            assert.include(yield* Effect.flip(Effect.tryPromise({ try: () => entrypoints.plugin.create(), catch: String })), 'host module missing');
            assert.include(yield* Queue.take(logs), 'host module missing');
        }),
    );
});
