import { assert, it } from '@effect/vitest';
import { assertDefined, assertSome, assertUndefined } from '@effect/vitest/utils';
import { Target } from '@rasm/automation-tools/target';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationError } from '@rasm/macos-automation/errors';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Array, Deferred, Duration, Effect, Fiber, Layer, Option, Ref, Schema, Stream, Struct } from 'effect';
import { KeyValueStore } from 'effect/persistence';
import { FakeApplication } from '#/fake-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeDictionary = Schema.decodeEffect(Schema.toCodecJson(Installation.ScriptingDictionary));
const decodeListing = Schema.decodeUnknownEffect(Schema.Struct({ installed: Schema.optionalKey(Schema.Json), applications: Schema.Array(Schema.Struct({ name: Schema.String, opens: Schema.optionalKey(Schema.Array(Schema.String)), instances: Schema.Array(Schema.Struct({ instance: Schema.String })) })) }));
const decodeQuit = Schema.decodeUnknownEffect(Schema.Struct({ quit: Schema.NonEmptyArray(Schema.Struct({ instance: Schema.Struct({ state: Schema.Struct({ _tag: Schema.String }) }), outcome: Schema.JsonObject })) }));

// --- [FIXTURES] ------------------------------------------------------------------------

const { container, installation, instance, open, withSupervisor } = FakeApplication;
const { LaunchEvent } = AutomationRpcs;
const launching = ({ instance: id, identifier, state }: Instance, { until = Effect.void, ...launch }: { readonly until?: Effect.Effect<unknown>; readonly created?: boolean; readonly replacedOnDisk?: boolean } = {}) =>
    Stream.make(LaunchEvent.cases.launched.make({ instance: id, identifier, created: true, replacedOnDisk: false, ...launch })).pipe(Stream.concat(Stream.fromEffectDrain(until)), Stream.concat(Stream.make(LaunchEvent.cases.state.make({ state }))));
const nested = Installation.make({ url: new URL('file:///Applications/Sketchbook.app/Contents/Helpers/Updater.app/'), identifier: 'test.updater', name: 'Updater', activationPolicy: 'accessory' });
const gallery = Installation.make({ url: new URL('file:///Applications/Gallery.app/'), identifier: 'test.gallery', name: 'Gallery', activationPolicy: 'regular' });
const opening = { action: 'open', application: 'Sketchbook' } as const;
const currentTarget = Target.use(Struct.get('currentOption'));

// --- [TESTS] ---------------------------------------------------------------------------

// --- [OPENING]

it.effect('refuses to open documents whose default applications differ, naming the defaults and every application that opens them all', () =>
    Effect.gen(function* () {
        const { call } = yield* open({ client: { installationsOpening: ({ document }) => Effect.succeed({ installations: document.pathname.endsWith('.sketch') ? [installation, gallery] : [gallery, installation], unreadable: [] }) } });
        const { message } = yield* Effect.flip(call('applications', { action: 'open', documents: ['file:///synthetic/draft.sketch', 'file:///synthetic/palette.gallery'] }));
        assert.strictEqual(message, 'application required, documents open by default in Sketchbook and Gallery, every document opens in Sketchbook and Gallery');
    }),
);

it.effect('reopens an application when open is given the instance id of a process that quit before server restart', () =>
    Effect.gen(function* () {
        const store = Layer.succeedContext(yield* Layer.build(KeyValueStore.layerMemory));
        const { handle } = yield* open({ store }).pipe(
            Effect.flatMap(({ call }) => call('applications', { action: 'open', application: instance.instance })),
            Effect.scoped,
        );
        const relaunched = Instance.Watched.make(Struct.assign(instance, { instance: Instance.fields.instance.make('777@888') }));
        yield* withSupervisor((settle) =>
            Effect.gen(function* () {
                const { call } = yield* open({ store, handle, running: [], client: { watch: () => Effect.succeed(relaunched), launch: () => launching(relaunched) } });
                yield* settle;
                const { value } = yield* call('applications', { action: 'open', application: instance.instance });
                assert.deepStrictEqual([value['target'], value['launched']], [relaunched.instance, { created: true }]);
            }),
        );
    }),
);

it.effect('targets a running instance by instance id without launching and activates when asked', () =>
    Effect.gen(function* () {
        const activations = yield* Ref.make<readonly string[]>([]);
        const { call } = yield* open({ read: () => Effect.succeed({ sequence: 1, elements: [container(1, 'main', { title: 'Canvas', children: [] })] }), client: { activate: ({ instance: id }) => Ref.update(activations, Array.append(id)).pipe(Effect.as({ _tag: 'foreground' as const })) } });
        const { value } = yield* call('applications', { action: 'open', application: instance.instance, activate: true, new: false });
        assert.deepStrictEqual(value, { target: instance.instance, activation: { _tag: 'foreground' }, tree: { sequence: 1, elements: [{ ref: 1, kind: 'window', title: 'Canvas' }] } });
        assert.deepStrictEqual(yield* Ref.get(activations), [instance.instance]);
    }),
);

it.effect('keeps the target of an open while the running list changes during it', () =>
    withSupervisor((settle) =>
        Effect.gen(function* () {
            const other = Instance.Watched.make(Struct.assign(instance, { instance: Instance.fields.instance.make('999@111'), identifier: 'test.other', name: 'Other', url: new URL('file:///Applications/Other.app/') }));
            const [launchStarted, listed] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
            const { call, run, list } = yield* open({ client: { launch: () => launching(instance, { until: launchStarted.pipe(Deferred.succeed<void>(undefined), Effect.andThen(Deferred.await(listed))) }) } });
            yield* list([]);
            const opened = yield* Effect.forkChild(call('applications', opening));
            yield* Deferred.await(launchStarted);
            yield* list([other]);
            yield* settle;
            yield* list([other, instance]);
            yield* settle;
            yield* Deferred.succeed(listed, undefined);
            assert.strictEqual((yield* Fiber.join(opened)).value['target'], instance.instance);
            assertSome((yield* run(currentTarget)).value, { application: installation, instance: instance.instance });
        }),
    ),
);

it.effect('refuses the target to a launch an open after it overtook', () =>
    Effect.gen(function* () {
        const [entered, release] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
        const newer = Instance.Watched.make(Struct.assign(instance, { instance: Instance.fields.instance.make('321@654') }));
        const launches = new Map([['/synthetic/first.sketch', { selected: instance, until: entered.pipe(Deferred.succeed<void>(undefined), Effect.andThen(Deferred.await(release))) }]]);
        const { call, run, list } = yield* open({
            client: {
                watch: ({ instance: id }) => Effect.succeed(id === newer.instance ? newer : instance),
                launch: ({ documents }) => {
                    const { selected, until } = launches.get(documents[0]?.pathname ?? '') ?? { selected: newer, until: Effect.void };
                    return launching(selected, { until });
                },
            },
        });
        yield* list([instance, newer]);
        yield* run(Effect.void);
        const older = yield* Effect.forkChild(Effect.flip(call('applications', { ...opening, documents: ['file:///synthetic/first.sketch'] })));
        yield* Deferred.await(entered);
        const recent = yield* call('applications', { ...opening, documents: ['file:///synthetic/second.sketch'] });
        yield* Deferred.succeed(release, undefined);
        assert.strictEqual((yield* Fiber.join(older)).message, 'Sketchbook: target preempted');
        assert.strictEqual(recent.value['target'], newer.instance);
        assertSome((yield* run(currentTarget)).value, { application: installation, instance: newer.instance });
    }),
);

it.effect('prints what a launch found: a replaced installation, the reply of its open command, and each document that failed', () =>
    Effect.gen(function* () {
        const missing = AutomationError.of({ _tag: 'absent' }, 'draft.sketch');
        const { call } = yield* open({ client: { launch: () => Stream.concat(launching(instance, { created: false, replacedOnDisk: true }), Stream.make(LaunchEvent.cases.opened.make({ reply: 'board' }), LaunchEvent.cases.failed.make({ failure: missing }))) } });
        const { value } = yield* call('applications', { ...opening, documents: ['file:///synthetic/draft.sketch'] });
        assert.deepStrictEqual(value['launched'], { replacedOnDisk: true, reply: 'board', failed: [{ _tag: 'AutomationError', reason: 'absent', values: [], message: missing.message }] });
    }),
);

it.effect('launches with the open parameters a call states, and quits in the mode it states', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly unknown[]>([]);
        const { call } = yield* open({ client: { launch: (request) => Stream.unwrap(Ref.update(requests, Array.append(request.openParameters)).pipe(Effect.as(launching(instance)))), quit: ({ mode }) => Ref.update(requests, Array.append(mode)).pipe(Effect.as({ state: instance.state })) } });
        yield* call('applications', { ...opening, openParameters: { template: 'board', visible: false } });
        yield* call('applications', { action: 'close', quitMode: 'discarding' });
        assert.deepStrictEqual(yield* Ref.get(requests), [{ template: 'board', visible: false }, 'discarding']);
    }),
);

// --- [CLOSING]

it.effect('refuses to close when this handle opened nothing', () =>
    Effect.gen(function* () {
        const { call } = yield* open();
        assert.strictEqual((yield* Effect.flip(call('applications', { action: 'close' }))).message, 'application required, no opened application running');
    }),
);

it.effect('refuses to close a copy of the application run from another place, naming the place', () =>
    Effect.gen(function* () {
        const { call, list } = yield* open();
        yield* list([Instance.Watched.make(Struct.assign(instance, { instance: Instance.fields.instance.make('555@1'), url: new URL('file:///Volumes/Other/Sketchbook.app/') }))]);
        assert.strictEqual((yield* Effect.flip(call('applications', { action: 'close', application: 'Sketchbook' }))).message, 'Sketchbook not open runs from file:///Volumes/Other/Sketchbook.app/, not opened by you');
    }),
);

it.effect.each([
    { application: 'Sketchbook', installed: 'stopped', expected: '555@1' },
    { application: 'Sketch', installed: 'stopped', expected: '555@1' },
    { application: 'Sketchbook', installed: 'running', expected: '555@1' },
    { application: 'Sketch', installed: 'running', expected: instance.instance },
])('asks $expected alone to quit for $application, where this handle opened the copy 555@1 and the installed one is $installed', ({ application, installed, expected }) =>
    Effect.gen(function* () {
        const quits = yield* Ref.make<readonly string[]>([]);
        const listed = Installation.make({ ...installation, bundleName: Option.some('Sketch') });
        const elsewhere = Installation.make({ ...listed, url: new URL('file:///Volumes/Other/Sketchbook.app/') });
        const copy = Instance.Watched.make(Struct.assign(instance, { instance: Instance.fields.instance.make('555@1'), url: elsewhere.url }));
        const { call } = yield* open({
            running: installed === 'running' ? [instance, copy] : [copy],
            installed: [listed],
            client: { watch: ({ instance: id }) => Effect.succeed(id === copy.instance ? copy : instance), installation: () => Effect.succeed(elsewhere), quit: ({ instance: id }) => Ref.update(quits, Array.append(id)).pipe(Effect.as({ state: instance.state })) },
        });
        yield* call('applications', { action: 'open', application: copy.instance });
        yield* call('applications', { action: 'close', application });
        assert.deepStrictEqual(yield* Ref.get(quits), [expected]);
    }),
);

it.effect.each([
    { parameters: { wait: 120_000 }, quitRequest: { within: Duration.minutes(2) } },
    { parameters: {}, quitRequest: {} },
])('hands the server the wait of a close and reports an application left running, given $parameters', ({ parameters, quitRequest }) =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly unknown[]>([]);
        const { call } = yield* open({ client: { quit: (request) => Ref.update(requests, Array.append<unknown>(request)).pipe(Effect.as({ state: instance.state })) } });
        yield* call('applications', { action: 'open', application: instance.instance });
        const { value } = yield* call('applications', { action: 'close', ...parameters });
        assert.deepStrictEqual(yield* Ref.get(requests), [{ instance: instance.instance, mode: 'asking', ...quitRequest }]);
        assert.deepStrictEqual((yield* decodeQuit(value)).quit, [{ instance: { state: { _tag: 'running' } }, outcome: {} }]);
    }),
);

it.effect.each([
    { first: 'answers', second: 'leaves' },
    { first: 'leaves', second: 'answers' },
] as const)('returns from close once the process asked to quit both $first and $second, the running list being what it leaves', ({ first, second }) =>
    withSupervisor((settle) =>
        Effect.gen(function* () {
            const exited = Instance.State.cases.exited.make({ termination: { _tag: 'status', status: 0 } });
            const answered = yield* Deferred.make<void>();
            const { call, list } = yield* open({ client: { quit: () => Effect.as(Deferred.await(answered), { state: exited }) } });
            const happen = { answers: Deferred.succeed(answered, undefined), leaves: list([]) };
            yield* call('applications', { action: 'open', application: instance.instance });
            const closing = yield* Effect.forkChild(call('applications', { action: 'close' }));
            yield* settle;
            yield* happen[first];
            yield* settle;
            assertUndefined(closing.pollUnsafe());
            yield* happen[second];
            yield* settle;
            assertDefined(closing.pollUnsafe());
            const { quit } = yield* Fiber.join(closing).pipe(Effect.flatMap(({ value }) => decodeQuit(value)));
            assert.deepStrictEqual(quit, [{ instance: { state: { _tag: 'exited' } }, outcome: {} }]);
        }),
    ),
);

// --- [LISTING]

it.effect.each([
    { presented: 'a titled window', shape: { title: 'Error reporting' } },
    { presented: 'an open popover', shape: { kind: 'popover' } },
] as const)('counts top-level installations and lists unregistered helpers only while they present $presented', ({ shape }) =>
    Effect.gen(function* () {
        const reportWindow = Struct.assign(Struct.omit(FakeApplication.window, ['kind', 'container']), { title: 'Error reporting' });
        const reporter = Instance.make(
            Struct.assign(Struct.omit(instance, ['language']), {
                instance: Instance.fields.instance.make('654@987'),
                identifier: 'test.reporter',
                name: 'Reporter',
                url: new URL('Contents/Helpers/Reporter.app/', installation.url),
                state: Instance.State.cases.running.make({ active: false, status: { _tag: 'responding' }, windows: [Struct.assign(Struct.omit(FakeApplication.window, ['kind', 'container']), shape)] }),
            }),
        );
        const idle = Instance.make(
            Struct.assign(reporter, { instance: Instance.fields.instance.make('987@654'), state: Instance.State.cases.running.make({ active: false, status: { _tag: 'responding' }, windows: [Struct.assign(reportWindow, { presented: false }), { ...reportWindow, number: reportWindow.number + 1, kind: 'menu' }] }) }),
        );
        const { call, list } = yield* open({
            installed: [installation, nested, gallery],
            client: {
                installations: () => Effect.succeed({ installations: [], unreadable: [] }),
                installation: ({ url }) => Effect.succeed(Installation.make({ url, identifier: reporter.identifier, name: 'Reporter', activationPolicy: 'accessory' })),
                dictionary: () => AutomationError.of({ _tag: 'absent' }, 'dictionary'),
            },
        });
        yield* list([instance, reporter, idle]);
        const counted = yield* Effect.flatMap(call('applications'), ({ value }) => decodeListing(value));
        yield* call('applications', { application: 'Reporter' });
        yield* list([instance, idle]);
        const listing = yield* Effect.flatMap(call('applications', { installed: true }), ({ value }) => decodeListing(value));
        assert.deepStrictEqual([counted.installed, listing.installed], [2, ['Gallery']]);
        assert.deepStrictEqual<unknown>(
            counted.applications.map(({ name, instances }) => [name, instances.map(Struct.get('instance'))]),
            [
                [installation.name, [instance.instance]],
                [reporter.name, [reporter.instance]],
            ],
        );
        assert.deepStrictEqual(listing.applications.map(Struct.get('name')), [installation.name]);
    }),
);

it.effect('lists the applications that open a document, and refuses a document none opens', () =>
    Effect.gen(function* () {
        const { call } = yield* open({ installed: [installation, gallery], client: { installationsOpening: ({ document }) => Effect.succeed({ installations: document.pathname.endsWith('.sketch') ? [installation] : [], unreadable: [] }) } });
        const draft = 'file:///synthetic/draft.sketch';
        const { applications } = yield* Effect.flatMap(call('applications', { documents: [draft] }), ({ value }) => decodeListing(value));
        assert.deepStrictEqual(
            applications.map(({ name, opens }) => [name, opens]),
            [['Sketchbook', [draft]]],
        );
        assert.strictEqual((yield* Effect.flip(call('applications', { documents: ['file:///synthetic/unknown.xyz'] }))).message, 'No application opening file:///synthetic/unknown.xyz, candidates: Sketchbook and Gallery');
    }),
);

// --- [DESCRIBING]

it.effect('prints the parameters of an open command as the dictionary of TextEdit states them', () =>
    Effect.gen(function* () {
        const parameters = [{ name: 'direct', code: '----', types: ['file'], list: true, enumerators: [] }];
        const dictionary = yield* decodeDictionary({ suite: [{ name: 'Standard Suite', code: 'core' }], class: [], 'record-type': [], 'value-type': [], enumeration: [], command: [{ name: 'open', code: 'aevtodoc', parameters }], open: { name: 'open', code: 'aevtodoc', parameters } });
        const { call } = yield* open({ client: { dictionary: () => Effect.succeed(dictionary) } });
        assert.deepStrictEqual((yield* call('applications', { application: 'Sketchbook' })).value['openParameters'], parameters);
    }),
);

it.effect.each([
    { described: 'declares itself scriptable', scriptable: Option.some(true), unreadable: [{ _tag: 'AutomationError', reason: 'absent', values: [], message: 'dictionary absent' }] },
    { described: 'does not', scriptable: Option.none<boolean>(), unreadable: undefined },
])('reports an unreadable dictionary only of an application that $described', ({ scriptable, unreadable }) =>
    Effect.gen(function* () {
        const row = Installation.make({ ...gallery, scriptable });
        const { call } = yield* open({ installed: [row], client: { dictionary: () => AutomationError.of({ _tag: 'absent' }, 'dictionary') } });
        assert.deepStrictEqual((yield* call('applications', { application: 'Gallery' })).value['unreadable'], unreadable);
    }),
);
