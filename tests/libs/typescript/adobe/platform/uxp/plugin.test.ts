import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Cause, Context, Deferred, Effect, Fiber, Formatter, Layer, Logger, Option, Queue, type Record, Schema } from 'effect';
import { vi } from 'vitest';
import { fakeUxpRuntime } from '#/fake-uxp-runtime';

// --- [TYPES] ---------------------------------------------------------------------------

type Entrypoints = {
    readonly plugin: { readonly create: () => Promise<void> };
    readonly commands: Record.ReadonlyRecord<string, { readonly run: () => Promise<void>; readonly cancel: () => Promise<void> }>;
    readonly panels: Record.ReadonlyRecord<string, { readonly show: (root: unknown) => Promise<void>; readonly hide: () => Promise<void>; readonly menuItems: readonly unknown[]; readonly invokeMenu: (id: string) => Promise<void> }>;
};

class Greeting extends Context.Service<Greeting, string>()('@rasm/test-uxp/plugin.test/Greeting') {}
class Root {
    readonly style: { color?: string } = {};
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const served = Effect.fnUntraced(function* <E>(services: Layer.Layer<Greeting, E>, options: Parameters<typeof UxpPlugin.serve<Greeting, E, string>>[1]) {
    const { setup } = yield* fakeUxpRuntime({ plugin: { 'manifest.json': Formatter.formatJson({ id: 'app.rasm.suite', host: { app: 'PS' }, requiredPermissions: {} }) } });
    const [registered, logged] = yield* Effect.all([Deferred.make<Entrypoints>(), Queue.unbounded<string>()]);
    const callbacks = new EventTarget();
    const themes = new Set<(theme: string) => void>();
    vi.stubGlobal('addEventListener', callbacks.addEventListener.bind(callbacks));
    vi.stubGlobal('removeEventListener', callbacks.removeEventListener.bind(callbacks));
    vi.stubGlobal('HTMLElement', Root);
    vi.stubGlobal('document', { theme: { getCurrent: () => 'dark', onUpdated: { addListener: (listener: (theme: string) => void) => themes.add(listener), removeListener: (listener: (theme: string) => void) => themes.delete(listener) } } });
    setup.mockImplementation((entrypoints) => {
        Deferred.doneUnsafe(registered, Schema.decodeUnknownEffect(Schema.declare((held): held is Entrypoints => typeof held === 'object'))(entrypoints).pipe(Effect.orDie));
    });
    yield* UxpPlugin.serve(services, options).pipe(Effect.provide(Logger.layer([Logger.make(({ cause }) => Queue.offerUnsafe(logged, Cause.pretty(cause)))])), Effect.forkScoped);
    return { entrypoints: yield* Deferred.await(registered), logged, themes, events: callbacks };
});
const greeted = Layer.succeed(Greeting, 'salaam');

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('UxpPlugin.serve', (suite) => {
    suite.effect(
        'runs a command over the services of its layer and its manifest, and rejects and logs the failure of one',
        Effect.fnUntraced(function* () {
            const answered = yield* Deferred.make<readonly string[]>();
            const { entrypoints, logged } = yield* served(greeted, {
                commands: {
                    greet: Effect.all([Greeting, UxpPlugin]).pipe(
                        Effect.flatMap(([greeting, { id }]) => Deferred.succeed(answered, [greeting, id])),
                        Effect.asVoid,
                    ),
                    fail: Effect.fail('no selection'),
                },
            });
            yield* Effect.promise(() => entrypoints.plugin.create());
            yield* Effect.promise(() => entrypoints.commands['greet']?.run() ?? Promise.reject(new Error('greet is not registered')));
            assert.deepStrictEqual(yield* Deferred.await(answered), ['salaam', 'app.rasm.suite']);
            const failure = yield* Effect.flip(Effect.tryPromise({ try: () => entrypoints.commands['fail']?.run() ?? Promise.resolve(), catch: String }));
            assert.include(failure, 'no selection');
            assert.include(yield* Queue.take(logged), 'no selection');
        }),
    );

    suite.effect(
        'cancels a running command, ending it with its finalizers',
        Effect.fnUntraced(function* () {
            const [started, ended] = yield* Effect.all([Deferred.make<void>(), Deferred.make<string>()]);
            const { entrypoints } = yield* served(greeted, { commands: { wait: Deferred.succeed(started, undefined).pipe(Effect.andThen(Effect.never), Effect.ensuring(Deferred.succeed(ended, 'finalized'))) } });
            const running = yield* Effect.forkChild(Effect.exit(Effect.promise(() => entrypoints.commands['wait']?.run() ?? Promise.resolve())), { startImmediately: true });
            yield* Deferred.await(started);
            yield* Effect.promise(() => entrypoints.commands['wait']?.cancel() ?? Promise.resolve());
            assert.strictEqual(yield* Deferred.await(ended), 'finalized');
            assert.isTrue((yield* Fiber.join(running))._tag === 'Failure');
        }),
    );

    suite.effect(
        'keeps what a panel acquires until it is hidden, and finalizes it before the panel shows again',
        Effect.fnUntraced(function* () {
            const seen = yield* Queue.unbounded<string>();
            const { entrypoints } = yield* served(greeted, { panels: { layers: () => Effect.asVoid(Effect.acquireRelease(Queue.offer(seen, 'acquired'), () => Queue.offer(seen, 'released'))) } });
            const panel = yield* Effect.fromNullishOr(entrypoints.panels['layers']);
            yield* Effect.promise(() => panel.show(new Root()));
            assert.strictEqual(yield* Queue.take(seen), 'acquired');
            yield* Effect.promise(() => panel.show(new Root()));
            assert.deepStrictEqual([yield* Queue.take(seen), yield* Queue.take(seen)], ['released', 'acquired']);
            yield* Effect.promise(() => panel.hide());
            assert.strictEqual(yield* Queue.take(seen), 'released');
        }),
    );

    suite.effect(
        'runs what a host calls back for in the scope of its panel, logs the failure of one, and ends the rest when the panel is hidden',
        Effect.fnUntraced(function* () {
            const [callbacks, running, ended] = yield* Effect.all([Deferred.make<(work: Effect.Effect<unknown, string>) => void>(), Deferred.make<void>(), Deferred.make<string>()]);
            const { entrypoints, logged } = yield* served(greeted, {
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
            assert.include(yield* Queue.take(logged), 'no layer under the pointer');
            run(
                Deferred.succeed(running, undefined).pipe(
                    Effect.andThen(Effect.never),
                    Effect.onInterrupt(() => Deferred.succeed(ended, 'interrupted')),
                ),
            );
            yield* Deferred.await(running);
            yield* Effect.promise(() => panel.hide());
            assert.deepStrictEqual([yield* Deferred.await(ended), yield* Queue.poll(logged)], ['interrupted', Option.none()]);
        }),
    );

    suite.effect(
        'colors a panel for the theme of the host, and again when the theme changes',
        Effect.fnUntraced(function* () {
            const { entrypoints, themes } = yield* served(greeted, { panels: { layers: () => Effect.void } });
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
            const chosen = yield* Queue.unbounded<string>();
            const menu = [{ id: 'reload', label: 'Reload', run: Effect.asVoid(Queue.offer(chosen, 'reload')) }, '-', { id: 'units', label: 'Units', submenu: [{ id: 'mm', label: 'Millimeters', checked: true, run: Effect.asVoid(Queue.offer(chosen, 'mm')) }] }] as const;
            const { entrypoints } = yield* served(greeted, { panels: { layers: { show: () => Effect.void, menu } } });
            const panel = yield* Effect.fromNullishOr(entrypoints.panels['layers']);
            assert.deepStrictEqual(panel.menuItems, [{ id: 'reload', label: 'Reload', enabled: true, checked: false }, '-', { id: 'units', label: 'Units', enabled: true, checked: false, submenu: [{ id: 'mm', label: 'Millimeters', enabled: true, checked: true }] }]);
            yield* Effect.promise(() =>
                panel
                    .invokeMenu('mm')
                    .then(() => panel.invokeMenu('units'))
                    .then(() => panel.invokeMenu('reload')),
            );
            assert.deepStrictEqual([yield* Queue.take(chosen), yield* Queue.take(chosen), yield* Queue.poll(chosen)], ['mm', 'reload', Option.none()]);
        }),
    );

    suite.effect(
        'logs a promise a plug-in left rejected, which the host reports as an event alone',
        Effect.fnUntraced(function* () {
            const { entrypoints, events, logged } = yield* served(greeted, {});
            yield* Effect.promise(() => entrypoints.plugin.create());
            events.dispatchEvent(Object.assign(new Event('unhandledrejection'), { reason: new Error('late') }));
            assert.include(yield* Queue.take(logged), 'late');
        }),
    );

    suite.effect(
        'rejects the creation of a plug-in whose services fail to build, and logs why',
        Effect.fnUntraced(function* () {
            const { entrypoints, logged } = yield* served(Layer.effect(Greeting, Effect.fail('host module missing')), {});
            assert.include(yield* Effect.flip(Effect.tryPromise({ try: () => entrypoints.plugin.create(), catch: String })), 'host module missing');
            assert.include(yield* Queue.take(logged), 'host module missing');
        }),
    );
});
