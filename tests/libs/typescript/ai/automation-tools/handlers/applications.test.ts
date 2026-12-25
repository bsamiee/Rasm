import { assert, it } from '@effect/vitest';
import { assertInstanceOf, assertTrue, assertUndefined } from '@effect/vitest/utils';
import { AutomationToolsError } from '@rasm/automation-tools/errors';
import { applications } from '@rasm/automation-tools/handlers/applications';
import { Target } from '@rasm/automation-tools/target';
import { Tools } from '@rasm/automation-tools/tools';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationError } from '@rasm/macos-automation/errors';
import { ServerHandle, ServerHandleStore } from '@rasm/mcp/server';
import { Array, Deferred, Duration, Effect, Fiber, Option, Predicate, Ref, Result, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { McpSchema } from 'effect/ai';
import { TestClock } from 'effect/testing';
import { SyntheticApplication } from '#/synthetic-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const state = ServerHandle.use((handle) => handle.get(Target));
const decodeDictionary = Schema.decodeEffect(Schema.toCodecJson(Installation.Dictionary));
const encodeApplications = Schema.encodeEffect(Tools.applications.successSchema);

// --- [FIXTURES] ------------------------------------------------------------------------

const { container, installation, instance, open, supervised } = SyntheticApplication;
const plain = { channel: Option.none(), drivenBy: Option.none() };
const nested = ApplicationCatalog.Application.make({ ...plain, url: new URL('file:///Applications/Sketchbook.app/Contents/Helpers/Updater.app/'), identifier: 'test.updater', name: 'Updater', product: 'Updater', activationPolicy: 'accessory' });
const gallery = ApplicationCatalog.Application.make({ ...plain, url: new URL('file:///Applications/Gallery.app/'), identifier: 'test.gallery', name: 'Gallery', product: 'Gallery', activationPolicy: 'regular' });

// --- [TESTS] ---------------------------------------------------------------------------

// --- [OPENING]

it.effect('refuses to open documents whose default applications differ, naming the defaults and every application that opens them all', () =>
    Effect.gen(function* () {
        const { run } = yield* open({ client: { installationsOpening: ({ document }) => Effect.succeed({ installations: document.pathname.endsWith('.sketch') ? [installation, gallery] : [gallery, installation], unreadable: [] }) } });
        const { value } = yield* run(Effect.flip(applications({ action: 'open', documents: [new URL('file:///synthetic/draft.sketch'), new URL('file:///synthetic/palette.gallery')] })));
        assertInstanceOf(value, McpSchema.InvalidParams);
        assert.include(value.message, 'documents open by default in Sketchbook and Gallery');
        assert.include(value.message, 'every document opens in Sketchbook and Gallery');
    }),
);

it.effect('reopens an application when open is given the instance id of a process that quit before server restart', () =>
    Effect.gen(function* () {
        const gone = Instance.fields.instance.make('321@654');
        const relaunched = Instance.Watched.make(Struct.assign(instance, { instance: Instance.fields.instance.make('777@888') }));
        const held = { bundle: installation.url.href, instance: gone };
        const restored = {
            handle: '019b76da-a800-7000-8000-000000000456',
            body: ServerHandleStore.Record.make({ state: { [Target.key]: { held, named: installation.url.href, attached: [installation.url.href], seen: [[gone, installation.url.href]], departed: [], opened: [gone] } }, dropped: 0, notices: [], calls: 2, used: 0, running: [] }),
        };
        const publish = yield* Deferred.make<SubscriptionRef.SubscriptionRef<readonly Instance[]>>();
        const { run, running, states } = yield* open({
            restored,
            catalog: { resolve: (query) => (query === installation.url.href ? Effect.succeed(installation) : Effect.die(new Error(`unexpected query: ${query}`))) },
            client: { watch: () => Effect.succeed(relaunched) },
            launch: Effect.fnUntraced(function* ({ url }, launching) {
                assert.strictEqual(url.href, installation.url.href);
                yield* SubscriptionRef.set(yield* Deferred.await(publish), [relaunched]);
                const began = { _tag: 'launched' as const, instance: relaunched.instance, identifier: relaunched.identifier, created: true, replacedOnDisk: false };
                yield* launching(began);
                return { ...began, state: Option.some(relaunched.state), opened: Option.none(), failed: [] };
            }),
        });
        yield* Deferred.succeed(publish, running);
        yield* SubscriptionRef.set(running, []);
        yield* states(Target).pipe(
            Stream.filter((targets) => targets.some(({ held: target }) => Option.isNone(target))),
            Stream.runHead,
        );
        const { value } = yield* run(applications({ action: 'open', application: gone }));
        assert('launched' in value);
        assert.strictEqual(value.target, relaunched.instance);
        assert.strictEqual(value.launched.created, true);
    }),
);

it.effect('targets a running instance by instance id without launching and activates when asked', () =>
    Effect.gen(function* () {
        const activations = yield* Ref.make<readonly string[]>([]);
        const { run } = yield* open({ read: () => Effect.succeed({ sequence: 1, elements: [container(1, 'main', { title: 'Canvas', children: [] })] }), client: { activate: ({ instance: given }) => Ref.update(activations, Array.append(given)).pipe(Effect.as({ _tag: 'foreground' as const })) } });
        const { value } = yield* run(applications({ action: 'open', application: instance.instance, activate: true }));
        assert('launched' in value);
        assert.strictEqual(value.target, instance.instance);
        assert.deepStrictEqual(value.activation, Result.succeed({ _tag: 'foreground' }));
        assert.deepStrictEqual(yield* Ref.get(activations), [instance.instance]);
    }),
);

it.effect('keeps the target of an open while the running list changes during it', () =>
    Effect.gen(function* () {
        const other = Instance.Watched.make(Struct.assign(instance, { instance: Instance.fields.instance.make('999@111'), identifier: 'test.other', name: 'Other', url: new URL('file:///Applications/Other.app/') }));
        const handles = yield* Deferred.make<{ readonly running: SubscriptionRef.SubscriptionRef<readonly Instance[]>; readonly states: Effect.Success<ReturnType<typeof open>>['states'] }>();
        const { run, running, states } = yield* open({
            launch: Effect.fnUntraced(function* (_, launching) {
                const { running: active, states: watchStates } = yield* Deferred.await(handles);
                const push = Effect.fnUntraced(function* (rows: readonly Instance[]) {
                    const ready = yield* Deferred.make<void>();
                    const queued = yield* Effect.forkChild(
                        watchStates(Target).pipe(
                            Stream.tap(() => Deferred.succeed(ready, undefined)),
                            Stream.drop(1),
                            Stream.take(1),
                            Stream.runDrain,
                        ),
                    );
                    yield* Deferred.await(ready);
                    yield* SubscriptionRef.set(active, rows);
                    yield* Fiber.join(queued);
                });
                yield* push([other]);
                yield* push([other, instance]);
                const began = { _tag: 'launched' as const, instance: instance.instance, identifier: instance.identifier, created: true, replacedOnDisk: false };
                yield* launching(began);
                return { ...began, state: Option.some(instance.state), opened: Option.none(), failed: [] };
            }),
        });
        yield* Deferred.succeed(handles, { running, states });
        yield* SubscriptionRef.set(running, []);
        const opened = yield* run(applications({ action: 'open', application: 'Sketchbook' }));
        assert('launched' in opened.value);
        assert.strictEqual(opened.value.target, instance.instance);
        const after = yield* run(state);
        assert.deepStrictEqual(after.value.held, Option.some({ bundle: installation.url.href, instance: instance.instance }));
        assert.deepStrictEqual(Array.fromIterable(after.value.opened), [instance.instance]);
        assert.deepStrictEqual(Array.fromIterable(after.value.seen), [[instance.instance, installation.url.href]]);
        assert.deepStrictEqual(Array.fromIterable(after.value.departed), []);
        const current = yield* run(Effect.scoped(Target.current));
        assert.strictEqual(current.value.live.instance, instance.instance);
    }),
);

it.effect('refuses the target to a launch an open after it overtook', () =>
    Effect.gen(function* () {
        const [entered, release] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
        const newer = Instance.Watched.make(Struct.assign(instance, { instance: Instance.fields.instance.make('321@654') }));
        const launches = new Map([['/synthetic/first.sketch', { selected: instance, held: entered.pipe(Deferred.succeed<void>(undefined), Effect.andThen(Deferred.await(release))) }]]);
        const { run, running } = yield* open({
            client: { watch: ({ instance: given }) => Effect.succeed(given === newer.instance ? newer : instance) },
            launch: Effect.fnUntraced(function* ({ documents }, launching) {
                const { selected, held } = launches.get(documents?.[0]?.pathname ?? '') ?? { selected: newer, held: Effect.void };
                const began = { _tag: 'launched' as const, instance: selected.instance, identifier: selected.identifier, created: true, replacedOnDisk: false };
                yield* launching(began);
                yield* held;
                return { ...began, state: Option.some(selected.state), opened: Option.none(), failed: [] };
            }),
        });
        yield* SubscriptionRef.set(running, [instance, newer]);
        yield* run(Effect.void);
        const older = yield* Effect.forkChild(run(Effect.flip(applications({ action: 'open', application: installation.name, documents: [new URL('file:///synthetic/first.sketch')] }))));
        yield* Deferred.await(entered);
        const recent = yield* run(applications({ action: 'open', application: installation.name, documents: [new URL('file:///synthetic/second.sketch')] }));
        yield* Deferred.succeed(release, undefined);
        const refused = yield* Fiber.join(older);
        assertInstanceOf(refused.value, AutomationToolsError);
        assert.deepStrictEqual(refused.value.reason, { _tag: 'TargetPreempted' });
        assert('launched' in recent.value);
        assert.strictEqual(recent.value.target, newer.instance);
        const current = yield* run(Effect.scoped(Target.current));
        assert.strictEqual(current.value.live.instance, newer.instance);
    }),
);

it.effect('prints what a launch found: a replaced installation, the reply of its open command, and each document that failed', () =>
    Effect.gen(function* () {
        const missing = AutomationError.of({ _tag: 'absent' }, 'draft.sketch');
        const { run } = yield* open({ launch: () => Effect.succeed({ _tag: 'launched' as const, instance: instance.instance, identifier: instance.identifier, created: false, replacedOnDisk: true, state: Option.some(instance.state), opened: Option.some('board'), failed: [missing] }) });
        const { value } = yield* run(applications({ action: 'open', application: installation.name, documents: [new URL('file:///synthetic/draft.sketch')] }));
        const shown = yield* encodeApplications(value);
        assert.deepStrictEqual(shown.launched, { replacedOnDisk: true, reply: 'board', failed: [{ _tag: 'AutomationError', reason: 'absent', values: [], message: missing.message }] });
    }),
);

// --- [CLOSING]

it.effect('refuses to close when this handle opened nothing', () =>
    Effect.gen(function* () {
        const { run } = yield* open();
        const { value } = yield* run(Effect.flip(applications({ action: 'close' })));
        assertInstanceOf(value, McpSchema.InvalidParams);
        assert.include(value.message, 'no opened application running');
    }),
);

it.effect('refuses to close a copy of the application run from another place, naming the place', () =>
    Effect.gen(function* () {
        const { run, running } = yield* open();
        yield* SubscriptionRef.set(running, [Instance.Watched.make(Struct.assign(instance, { instance: Instance.fields.instance.make('555@1'), url: new URL('file:///Volumes/Other/Sketchbook.app/') }))]);
        const { value } = yield* run(Effect.flip(applications({ action: 'close', application: 'Sketchbook' })));
        assertInstanceOf(value, AutomationError);
        assert.strictEqual(value.reason._tag, 'notOpen');
        assert.deepStrictEqual(value.values, ['runs from file:///Volumes/Other/Sketchbook.app/, not opened by you']);
    }),
);

it.effect('reports a quit unanswered within the wait given as failed, the application still running', () =>
    Effect.gen(function* () {
        const asked = yield* Deferred.make<void>();
        const { run } = yield* open({ client: { quit: () => asked.pipe(Deferred.succeed<void>(undefined), Effect.andThen(Effect.never)) } });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const closing = yield* Effect.forkChild(run(applications({ action: 'close', wait: Duration.seconds(5) })));
        yield* Deferred.await(asked);
        yield* TestClock.adjust('4999 millis');
        assertUndefined(closing.pollUnsafe());
        yield* TestClock.adjust('1 millis');
        const { value } = yield* Fiber.join(closing);
        assert('quit' in value);
        assert.deepStrictEqual(
            value.quit.map(({ outcome, instance: { state: left } }) => [Result.isFailure(outcome), left._tag]),
            [[true, 'running']],
        );
    }),
);

it.effect('returns from close once the process that answered its quit leaves the running list', () =>
    supervised(
        Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
            const exited = Instance.State.cases.exited.make({ termination: { _tag: 'status', status: 0 } });
            const { run, running } = yield* open({ client: { quit: () => Effect.succeed({ state: exited }) } });
            yield* run(Target.set({ row: installation, instance: instance.instance }));
            const closing = yield* Effect.forkChild(run(applications({ action: 'close' })));
            yield* settle;
            assertUndefined(closing.pollUnsafe());
            yield* SubscriptionRef.set(running, []);
            const { value } = yield* Fiber.join(closing);
            assert('quit' in value);
            assert.deepStrictEqual(
                value.quit.map(({ outcome, instance: { state: left } }) => [outcome, left]),
                [[Result.succeed({}), exited]],
            );
        }),
    ),
);

// --- [LISTING]

it.effect('counts top-level installations and lists unregistered helpers only while they present a window', () =>
    Effect.gen(function* () {
        const bundles = yield* SubscriptionRef.make({ [installation.url.href]: installation, [nested.url.href]: nested, [gallery.url.href]: gallery });
        const { run, running } = yield* open({ catalog: { byBundle: SubscriptionRef.get(bundles) } });
        const reportWindow = Struct.assign(Struct.omit(SyntheticApplication.window, ['kind', 'container']), { title: 'Error reporting' });
        const reporter = Instance.make(
            Struct.assign(Struct.omit(instance, ['language']), {
                instance: Instance.fields.instance.make('654@987'),
                identifier: 'test.reporter',
                name: 'Reporter',
                url: new URL('Contents/Helpers/Reporter.app/', installation.url),
                state: Instance.State.cases.running.make({ active: false, status: { _tag: 'responding' }, windows: [reportWindow] }),
            }),
        );
        const idle = Instance.make(
            Struct.assign(reporter, { instance: Instance.fields.instance.make('987@654'), state: Instance.State.cases.running.make({ active: false, status: { _tag: 'responding' }, windows: [Struct.assign(reportWindow, { presented: false }), { ...reportWindow, number: reportWindow.number + 1, kind: 'menu' }] }) }),
        );
        yield* SubscriptionRef.set(running, [instance, reporter, idle]);
        const counted = yield* run(applications({}));
        const found = ApplicationCatalog.Application.make({ ...plain, url: reporter.url, identifier: reporter.identifier, name: reporter.identifier, product: reporter.identifier, activationPolicy: 'accessory' });
        yield* SubscriptionRef.update(bundles, (rows) => ({ ...rows, [found.url.href]: found }));
        yield* SubscriptionRef.set(running, [instance, idle]);
        const named = yield* run(applications({ installed: true }));
        assert('installed' in counted.value && 'installed' in named.value);
        assert.deepStrictEqual([counted.value.installed, named.value.installed], [2, ['Gallery']]);
        assert.deepStrictEqual(
            counted.value.applications.map(({ name, instances }) => [name, instances.map(Struct.get('instance'))]),
            [
                [installation.name, [instance.instance]],
                [reporter.name, [reporter.instance]],
            ],
        );
        assert.deepStrictEqual(named.value.applications.map(Struct.get('name')), [installation.name]);
    }),
);

it.effect('lists the applications that open a document, and refuses a document none opens', () =>
    Effect.gen(function* () {
        const { run } = yield* open({ catalog: { byBundle: Effect.succeed({ [installation.url.href]: installation, [gallery.url.href]: gallery }) }, client: { installationsOpening: ({ document }) => Effect.succeed({ installations: document.pathname.endsWith('.sketch') ? [installation] : [], unreadable: [] }) } });
        const draft = new URL('file:///synthetic/draft.sketch');
        const { value } = yield* run(applications({ documents: [draft] }));
        assert('applications' in value);
        assert.deepStrictEqual(
            value.applications.map(({ name, opens }) => [name, opens]),
            [['Sketchbook', [draft]]],
        );
        const refused = yield* run(Effect.flip(applications({ documents: [new URL('file:///synthetic/unknown.xyz')] })));
        assertTrue(Predicate.isTagged(refused.value, 'SearchError'));
    }),
);

// --- [DESCRIBING]

it.effect('prints the parameters of an open command as the dictionary of TextEdit states them', () =>
    Effect.gen(function* () {
        const parameters = [{ name: 'direct', code: '----', types: ['file'], list: true, enumerators: [] }];
        const dictionary = yield* decodeDictionary({ suite: [{ name: 'Standard Suite', code: 'core' }], class: [], 'record-type': [], 'value-type': [], enumeration: [], command: [{ name: 'open', code: 'aevtodoc', parameters }], open: { name: 'open', code: 'aevtodoc', parameters } });
        const { run } = yield* open({ client: { dictionary: () => Effect.succeed(dictionary) } });
        const { value } = yield* run(applications({ application: 'Sketchbook' }));
        const shown = yield* encodeApplications(value);
        assert.deepStrictEqual(shown.opening, parameters);
    }),
);

it.effect.each([
    { described: 'declares itself scriptable', scriptable: Option.some(true), unread: ['dictionary absent'] },
    { described: 'does not', scriptable: Option.none<boolean>(), unread: [] },
])('reports an unreadable dictionary as $unread of an application that $described', ({ scriptable, unread }) =>
    Effect.gen(function* () {
        const row = ApplicationCatalog.Application.make({ ...gallery, scriptable });
        const { run } = yield* open({ catalog: { find: () => Effect.succeed(row) }, client: { dictionary: () => AutomationError.of({ _tag: 'absent' }, 'dictionary') } });
        const { value } = yield* run(applications({ application: 'Gallery' }));
        assert('installation' in value);
        assert.deepStrictEqual(value.unread.map(Struct.get('message')), unread);
    }),
);
