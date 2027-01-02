import { assert, it } from '@effect/vitest';
import { assertDefined, assertSome, assertUndefined } from '@effect/vitest/utils';
import { Target } from '@rasm/automation-tools/target';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Array, Deferred, Duration, Effect, Fiber, Layer, Option, Ref, Result, Schema, Stream, Struct } from 'effect';
import { KeyValueStore } from 'effect/persistence';
import { FakeApplication } from '#/fake-application';

// --- [VALUES] --------------------------------------------------------------------------

const { LaunchEvent } = AutomationRpcs;
const currentTarget = Target.use(Struct.get('currentOption'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeDictionary = Schema.decodeEffect(Schema.toCodecJson(Installation.ScriptingDictionary));
const decodeFacts = Schema.decodeUnknownEffect(Schema.Struct({ identifier: Schema.String, url: Schema.String, scriptable: Schema.optionalKey(Schema.Boolean), quarantine: Schema.optionalKey(Schema.JsonObject) }));
const decodeFailures = (value: unknown) => Effect.map(Schema.decodeUnknownEffect(Schema.Struct({ unreadable: Schema.optionalKey(Schema.Array(Schema.Struct({ message: Schema.String }))) }))(value), Struct.get('unreadable'));
const decodeListing = Schema.decodeUnknownEffect(Schema.Struct({ installed: Schema.optionalKey(Schema.Json), applications: Schema.Array(Schema.Struct({ name: Schema.String, opens: Schema.optionalKey(Schema.Array(Schema.String)), instances: Schema.Array(Schema.Struct({ instance: Schema.String })) })) }));
const decodeQuit = Schema.decodeUnknownEffect(Schema.Struct({ quit: Schema.NonEmptyArray(Schema.Struct({ instance: Schema.Struct({ state: Schema.Struct({ _tag: Schema.String }) }), outcome: Schema.JsonObject })) }));

// --- [FIXTURES] ------------------------------------------------------------------------

const { container, installation, instance, open, withSupervisor } = FakeApplication;

const downloaded = { agentName: 'Safari', agentBundleIdentifier: 'com.apple.Safari', dataURL: new URL('https://cdn.example.com/Gallery.dmg') };
const gallery = Installation.make({ url: new URL('file:///Applications/Gallery.app/'), identifier: 'test.gallery', name: 'Gallery', activationPolicy: 'regular' });
const nested = Installation.make({ url: new URL('file:///Applications/Sketchbook.app/Contents/Helpers/Updater.app/'), identifier: 'test.updater', name: 'Updater', activationPolicy: 'accessory' });
const opening = { action: 'open', application: 'Sketchbook' } as const;

const launching = ({ instance: id, identifier, state }: Instance, { until = Effect.void, ...launch }: { readonly until?: Effect.Effect<unknown>; readonly created?: boolean; readonly replacedOnDisk?: boolean } = {}) =>
    Stream.make(LaunchEvent.cases.launched.make({ instance: id, identifier, created: true, replacedOnDisk: false, ...launch })).pipe(Stream.concat(Stream.fromEffectDrain(until)), Stream.concat(Stream.make(LaunchEvent.cases.state.make({ state }))));

// --- [TESTS] ---------------------------------------------------------------------------

// --- [OPENING]

it.effect('opens repeated documents once through their common default when the first interface read goes unanswered', () =>
    Effect.gen(function* () {
        const launches = yield* Ref.make<readonly unknown[]>([]);
        const draft = 'file:///synthetic/draft.sketch';
        const first = yield* Ref.make(true);
        const { call } = yield* open({
            read: () => Effect.fail(AutomationError.of({ _tag: 'unanswered' }, 'launch')).pipe(Effect.when(Ref.getAndSet(first, false)), Effect.as({ sequence: 1, elements: [] })),
            client: {
                installationsOpening: ({ document }) => Effect.succeed({ installations: [gallery, installation], default: document.pathname.endsWith('.sketch') ? installation.url : gallery.url, unreadable: [] }),
                launch: ({ url, documents, activate }) => Stream.unwrap(Effect.as(Ref.update(launches, Array.append({ url, documents: documents.map(Struct.get('href')), activate })), launching(instance))),
            },
        });
        const { value } = yield* call('applications', { action: 'open', documents: [draft, draft], activate: true });
        assert.deepStrictEqual(value['tree'], { sequence: 1 });
        const { message } = yield* Effect.flip(call('applications', { action: 'open', documents: [draft, 'file:///synthetic/palette.gallery'] }));
        assert.deepStrictEqual(yield* Ref.get(launches), [{ url: installation.url, documents: [draft, draft], activate: true }]);
        assert.strictEqual(message, 'application required, documents open by default in Sketchbook and Gallery, every document opens in Gallery and Sketchbook');
    }),
);

it.effect('refuses a departed instance after restart even when the same PID runs its bundle again, and launches only with new', () =>
    Effect.gen(function* () {
        const store = Layer.succeedContext(yield* Layer.build(KeyValueStore.layerMemory));
        const { handle } = yield* open({ store }).pipe(
            Effect.flatMap(({ call }) => call('applications', { action: 'open', application: instance.instance })),
            Effect.scoped,
        );
        const sibling = Instance.Watched.make(Struct.assign(instance, { instance: Instance.fields.instance.make('123@789') }));
        const relaunched = Instance.Watched.make(Struct.assign(instance, { instance: Instance.fields.instance.make('777@888') }));
        yield* withSupervisor(function* (settle) {
            const requests = yield* Ref.make<readonly unknown[]>([]);
            const { call, run } = yield* open({
                store,
                handle,
                running: [sibling],
                client: { watch: (request) => Effect.succeed(request.instance === sibling.instance ? sibling : relaunched), launch: (request) => Stream.unwrap(Effect.as(Ref.update(requests, Array.append(Struct.pick(request, ['url', 'new', 'instance']))), launching(relaunched))) },
            });
            yield* settle;
            const exact = { action: 'open', application: instance.instance };
            assert.strictEqual((yield* Effect.flip(call('applications', exact))).message, '123@456 not open');
            assert.deepStrictEqual((yield* run(currentTarget)).value, Option.none());
            yield* call('applications', { action: 'open', application: sibling.instance });
            assert.strictEqual((yield* Effect.flip(call('applications', { ...exact, documents: ['file:///synthetic/draft.sketch'] }))).message, '123@456 not open');
            assertSome((yield* run(currentTarget)).value, { application: installation, instance: sibling.instance });
            assert.deepStrictEqual(yield* Ref.get(requests), []);
            const { value } = yield* call('applications', { ...exact, new: true });
            assert.deepStrictEqual(yield* Ref.get(requests), [{ url: installation.url, new: true }]);
            assert.deepStrictEqual([value['target'], value['launched']], [relaunched.instance, { created: true }]);
        });
    }),
);

it.effect('repeats only the unanswered outline read when attaching to a running instance', () =>
    Effect.gen(function* () {
        const activations = yield* Ref.make<readonly string[]>([]);
        const first = yield* Ref.make(true);
        const { call } = yield* open({
            read: () => Effect.fail(AutomationError.of({ _tag: 'unanswered' }, 'attach')).pipe(Effect.when(Ref.getAndSet(first, false)), Effect.as({ sequence: 1, elements: [container(1, 'main', { title: 'Canvas', children: [] })] })),
            client: { activate: ({ instance: id }) => Ref.update(activations, Array.append(id)).pipe(Effect.as({ _tag: 'foreground' as const })) },
        });
        const { value } = yield* call('applications', { action: 'open', application: instance.instance, activate: true, new: false });
        assert.deepStrictEqual(value, { target: instance.instance, activation: { _tag: 'foreground' }, tree: { sequence: 1, elements: [{ ref: 1, kind: 'window', title: 'Canvas' }] } });
        assert.deepStrictEqual(yield* Ref.get(activations), [instance.instance]);
    }),
);

it.effect('keeps the target of an open while the running list changes during it', () =>
    withSupervisor(function* (settle) {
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

it.effect('refuses the target to an open whose first read outlasts a later open, and keeps the interface of the later one', () =>
    Effect.gen(function* () {
        const [entered, release] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
        const newer = Instance.Watched.make(Struct.assign(instance, { instance: Instance.fields.instance.make('321@654') }));
        const { call, run } = yield* open({
            running: [instance, newer],
            client: {
                watch: ({ instance: id }) => Effect.succeed(id === newer.instance ? newer : instance),
                interface: ({ instance: id }) =>
                    id === newer.instance
                        ? Effect.succeed({ sequence: 1, elements: [container(1, 'newer', { title: 'Newer', children: [] })] })
                        : Effect.as(Effect.andThen(Deferred.succeed(entered, undefined), Deferred.await(release)), { sequence: 90, elements: [container(1, 'older', { title: 'Older', children: [] })] }),
            },
        });
        yield* run(Effect.void);
        const older = yield* Effect.forkChild(Effect.flip(call('applications', { action: 'open', application: instance.instance })));
        yield* Deferred.await(entered);
        yield* call('applications', { action: 'open', application: newer.instance });
        yield* Deferred.succeed(release, undefined);
        assert.strictEqual((yield* Fiber.join(older)).message, 'Sketchbook: target preempted');
        assertSome((yield* run(currentTarget)).value, { application: installation, instance: newer.instance });
        assert.deepStrictEqual((yield* call('inspect')).value['tree'], { sequence: 1, elements: [{ ref: 1, kind: 'window', title: 'Newer' }] });
    }),
);

it.effect('prints what a launch found: a replaced installation, the reply of its open command, and each document that failed', () =>
    Effect.gen(function* () {
        const missing = AutomationError.of({ _tag: 'absent' }, 'draft.sketch');
        const { call } = yield* open({
            client: {
                launch: () =>
                    Stream.concat(
                        launching(instance, { created: false, replacedOnDisk: true }),
                        Stream.make(LaunchEvent.cases.activated.make({ activation: Result.fail(AutomationError.of({ _tag: 'foregroundRequired' }, 'Sketchbook')) }), LaunchEvent.cases.opened.make({ reply: 'board' }), LaunchEvent.cases.failed.make({ failure: missing })),
                    ),
            },
        });
        const { value } = yield* call('applications', { ...opening, documents: ['file:///synthetic/draft.sketch'], activate: true });
        assert.deepStrictEqual(value['activation'], { $error: { _tag: 'AutomationError', reason: 'foregroundRequired', values: [], message: 'Sketchbook foreground required' } });
        assert.deepStrictEqual(value['launched'], { replacedOnDisk: true, reply: 'board', failed: [{ _tag: 'AutomationError', reason: 'absent', values: [], message: missing.message }] });
    }),
);

it.effect('launches with the open parameters a call states, and quits in the mode it states', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly unknown[]>([]);
        const { call } = yield* open({
            client: { launch: (request) => Stream.unwrap(Ref.update(requests, Array.append(Struct.pick(request, ['instance', 'openParameters', 'presentation', 'within']))).pipe(Effect.as(launching(instance)))), quit: ({ mode }) => Ref.update(requests, Array.append(mode)).pipe(Effect.as({ state: instance.state })) },
        });
        yield* call('applications', { action: 'open', application: instance.instance, openParameters: { template: 'board', visible: false } });
        yield* call('applications', { action: 'open', application: instance.instance, presentation: { hides: true, restoresState: false }, within: 0 });
        yield* call('applications', { action: 'close', quitMode: 'discarding' });
        assert.deepStrictEqual(yield* Ref.get(requests), [{ instance: instance.instance, openParameters: { template: 'board', visible: false } }, { instance: instance.instance, openParameters: {}, presentation: { hides: true, restoresState: false }, within: Duration.zero }, 'discarding']);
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
    withSupervisor(function* (settle) {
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
);

// --- [LISTING]

it.effect.each([
    { presented: 'a titled window', shape: { title: 'Error reporting' } },
    { presented: 'an open popover', shape: { kind: 'popover' } },
] as const)('counts top-level installations and lists unregistered helpers only while they present $presented', ({ shape }) =>
    Effect.gen(function* () {
        const reportWindow = Struct.assign(Struct.omit(FakeApplication.window, ['kind', 'container']), { title: 'Error reporting' });
        const reporter = Instance.make(
            Struct.assign(Struct.omit(instance, ['language', 'referenceScope']), {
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
        const lookups = yield* Ref.make<readonly string[]>([]);
        const { call } = yield* open({ installed: [installation, gallery], client: { installationsOpening: ({ document }) => Ref.update(lookups, Array.append(document.href)).pipe(Effect.as({ installations: document.pathname.endsWith('.sketch') ? [installation] : [], unreadable: [] })) } });
        const draft = 'file:///synthetic/draft.sketch';
        const { applications } = yield* Effect.flatMap(call('applications', { documents: [draft, draft] }), ({ value }) => decodeListing(value));
        assert.deepStrictEqual(yield* Ref.get(lookups), [draft]);
        assert.deepStrictEqual(
            applications.map(({ name, opens }) => [name, opens]),
            [['Sketchbook', [draft]]],
        );
        assert.strictEqual((yield* Effect.flip(call('applications', { documents: ['file:///synthetic/unknown.xyz'] }))).message, 'No application opening file:///synthetic/unknown.xyz, candidates: Sketchbook and Gallery');
        assert.strictEqual((yield* Effect.flip(call('applications', { action: 'open', documents: [draft] }))).message, 'application required, no default application was reported for file:///synthetic/draft.sketch, every document opens in Sketchbook');
    }),
);

// --- [DESCRIBING]

it.effect('describes the first unversioned window and dialog from a live map and a fresh reader', () =>
    Effect.gen(function* () {
        const window = FakeApplication.entry('Canvas', {});
        const dialog = FakeApplication.entry('Export', {});
        const map = new InterfaceMap({ application: InterfaceMap.empty.application, containers: { main: window, export: { ...dialog, container: { ...dialog.container, kind: 'dialog' } } } });
        const client = { installation: () => Effect.succeed(installation), dictionary: () => Effect.fail(AutomationError.of({ _tag: 'absent' }, 'dictionary')) };
        const live = yield* open({ map, client });
        const request = { application: installation.name };
        const expected = { en: { containers: { window: 1, dialog: 1 }, earlier: 0, unopened: 0 } };
        assert.deepStrictEqual((yield* live.call('applications', request)).value['maps'], expected);
        const fresh = yield* open({ folder: live.folder, client });
        assert.deepStrictEqual((yield* fresh.call('applications', request)).value['maps'], expected);
    }),
);

it.effect('reads App Intents only for the application described and prints its open command parameters', () =>
    Effect.gen(function* () {
        const parameters = [{ name: 'direct', code: '----', types: ['file'], list: true, enumerators: [] }];
        const dictionary = yield* decodeDictionary({ suite: [{ name: 'Standard Suite', code: 'core' }], class: [], 'record-type': [], 'value-type': [], enumeration: [], scriptCandidates: [], command: [{ name: 'open', code: 'aevtodoc', parameters }], open: { name: 'open', code: 'aevtodoc', parameters } });
        const appIntents = [{ identifier: 'draw', title: 'Draw', openAppWhenRun: false, supportedModes: ['background', 'deferred'], parameters: [{ name: 'color', isOptional: false }] }] as const;
        const drivenBy = { prefixes: [gallery.identifier], server: 'gallery-tools', scope: gallery.name };
        const requests = yield* Ref.make<readonly string[]>([]);
        const { call } = yield* open({
            installed: [installation, Installation.make({ ...gallery, claim: Option.some(drivenBy) })],
            client: {
                installation: ({ url }) => Effect.andThen(Ref.update(requests, Array.append(url.href)), url.href === gallery.url.href ? AutomationError.of({ _tag: 'absent' }, 'Gallery metadata') : Effect.succeed(Installation.make({ ...installation, appIntents: Option.some(appIntents) }))),
                dictionary: () => Effect.succeed(dictionary),
            },
        });
        yield* call('applications', { installed: true });
        const { value } = yield* call('applications', { application: 'Sketchbook' });
        assert.deepStrictEqual(yield* Ref.get(requests), [installation.url.href]);
        assert.deepStrictEqual(value['openParameters'], parameters);
        assert.deepStrictEqual((yield* Schema.decodeUnknownEffect(Schema.JsonObject)(value['installation']))['appIntents'], appIntents);
        const claimed = yield* call('applications', { application: gallery.name });
        assert.deepStrictEqual((yield* Schema.decodeUnknownEffect(Schema.JsonObject)(claimed.value['installation']))['drivenBy'], drivenBy);
        assertUndefined(claimed.value['openParameters']);
        assert.deepStrictEqual(claimed.value['unreadable'], [{ _tag: 'AutomationError', reason: 'absent', values: [], message: 'Gallery metadata absent' }]);
    }),
);

it.effect.each([
    { detail: 'gains scripting support', listed: gallery, fresh: Installation.make({ ...gallery, scriptable: Option.some(true), quarantine: Option.some(downloaded) }), facts: { scriptable: true, quarantine: { ...downloaded, dataURL: downloaded.dataURL.href } }, unreadable: ['dictionary absent'] },
    { detail: 'loses scripting support and quarantine', listed: Installation.make({ ...gallery, scriptable: Option.some(true), quarantine: Option.some(downloaded) }), fresh: gallery, facts: {}, unreadable: undefined },
    { detail: 'cannot read quarantine', listed: Installation.make({ ...gallery, quarantine: Option.some(downloaded) }), fresh: Installation.make({ ...gallery, unreadable: [AutomationError.of({ _tag: 'reported', code: 'refused' }, 'quarantine')] }), facts: {}, unreadable: ['quarantine refused'] },
    { detail: 'reports only an origin URL', listed: gallery, fresh: Installation.make({ ...gallery, quarantine: Option.some({ originURL: new URL('https://example.com/Gallery') }) }), facts: { quarantine: { originURL: 'https://example.com/Gallery' } }, unreadable: undefined },
])('reports current metadata when the listed bundle $detail', ({ listed, fresh, facts, unreadable }) =>
    Effect.gen(function* () {
        const { call } = yield* open({ installed: [listed], client: { installation: () => Effect.succeed(fresh), dictionary: () => AutomationError.of({ _tag: 'absent' }, 'dictionary') } });
        const { value } = yield* call('applications', { application: 'Gallery' });
        assert.deepStrictEqual(Struct.pick(yield* decodeFacts(value['installation']), ['scriptable', 'quarantine']), facts);
        assert.deepStrictEqual((yield* decodeFailures(value))?.map(Struct.get('message')), unreadable);
    }),
);

it.effect.each([
    { replacement: 'another application at its place', fresh: Installation.make({ ...gallery, identifier: 'test.replacement', scriptable: Option.some(false) }) },
    { replacement: 'a copy from another place', fresh: Installation.make({ ...gallery, url: new URL('file:///Volumes/Other/Gallery.app/'), scriptable: Option.some(false) }) },
])('describes an application as it was listed where its bundle now holds $replacement, and offers none of that one’s open parameters', ({ fresh }) =>
    Effect.gen(function* () {
        const parameters = [{ name: 'direct', code: '----', types: ['file'], list: true, enumerators: [] }];
        const dictionary = yield* decodeDictionary({ suite: [], class: [], 'record-type': [], 'value-type': [], enumeration: [], scriptCandidates: [], command: [], open: { name: 'open', code: 'aevtodoc', parameters } });
        const { call } = yield* open({ installed: [Installation.make({ ...gallery, scriptable: Option.some(true) })], client: { installation: () => Effect.succeed(fresh), dictionary: () => Effect.succeed(dictionary) } });
        const { value } = yield* call('applications', { application: 'Gallery' });
        assert.deepStrictEqual(Struct.pick(yield* decodeFacts(value['installation']), ['identifier', 'url', 'scriptable']), { identifier: gallery.identifier, url: gallery.url.href, scriptable: true });
        assertUndefined(value['openParameters']);
        assert.deepStrictEqual((yield* decodeFailures(value))?.map(Struct.get('message')), ['Gallery absent']);
    }),
);
