import { layer as nodeServicesLayer } from '@effect/platform-node/NodeServices';
import { assert, layer } from '@effect/vitest';
import { assertDefined } from '@effect/vitest/utils';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import type { InterfaceSnapshot } from '@rasm/macos-automation/interface/snapshot';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Array, DateTime, Deferred, Effect, FileSystem, Function, Layer, Option, Path, Predicate, Record, Schema, Stream, Struct } from 'effect';
import { SqlClient } from 'effect/sql';
import { TestConsole } from 'effect/testing';
import { SampleApplication } from '#/interface/sample-application';
import messages from '#/server-messages.json' with { type: 'json' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const storedReads = Effect.flatMap(SqlClient.SqlClient, (sql) => sql`SELECT locator, body ->> '$.container.stats.last' AS last FROM containers ORDER BY locator`);
const decodePush = Schema.decodeUnknownEffect(Schema.toCodecJson(AutomationRpcs.Event.cases.observed));
const observing = (read: InterfaceSnapshot) => (map: InterfaceMap) => map.observe(read, OWNER);

// --- [FIXTURES] ------------------------------------------------------------------------

const { BUNDLE, BUTTON, BUTTON_SHAPE, DIALOG, DOCUMENT, LAYOUT, NEW, OWNER, START, instant, newDocument, observation } = SampleApplication;
const storageLayer = Effect.map(Effect.all([FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped()), Path.Path]), ([folder, path]) => InterfaceMaps.database.layer(SqliteNode.layer({ filename: path.join(folder, 'map.sqlite') })));
const unlisted = { installed: { get: Effect.never, changes: Stream.never }, instances: { get: Effect.never, changes: Stream.never }, watchId: () => Option.none(), isLive: Function.constFalse, listed: () => Option.none(), follow: () => Stream.never };

// --- [TESTS] ---------------------------------------------------------------------------

layer(nodeServicesLayer, { buildPerTest: true })('InterfaceMaps', (suite) => {
    suite.effect(
        'reads back on a second start every container the first start wrote',
        Effect.fnUntraced(function* () {
            const opened = yield* storageLayer;
            const storedMap = yield* InterfaceMaps.open(BUNDLE, 'en').pipe(
                Effect.tap(({ modify }) => Effect.forEach(newDocument, (read) => modify(observing(read)))),
                Effect.flatMap(Struct.get('get')),
                Effect.scoped,
                Effect.provide(opened),
            );
            assert.deepStrictEqual(Record.keys(storedMap.containers).toSorted(), [DIALOG, LAYOUT].toSorted());
            assert.deepStrictEqual(yield* InterfaceMaps.read(BUNDLE, 'en').pipe(Effect.provide(Layer.fresh(opened))), storedMap);
        }),
    );

    suite.effect(
        'writes a container only when a read changed what it remembers',
        Effect.fnUntraced(function* () {
            const opened = yield* storageLayer;
            const [, dialog] = newDocument;
            const original = [
                { locator: DIALOG, last: instant(1) },
                { locator: LAYOUT, last: instant(0) },
            ];
            yield* Effect.gen(function* () {
                const map = yield* InterfaceMaps.open(BUNDLE, 'en');
                yield* Effect.forEach(newDocument, (read) => map.modify(observing(read)));
                assert.deepStrictEqual(yield* storedReads, original);
                yield* Effect.forEach(newDocument, (read) => map.modify(observing(Struct.assign(read, { at: DateTime.add(read.at, { minutes: 1 }) }))));
                assert.deepStrictEqual(yield* storedReads, original);
                const { [LAYOUT]: opener } = (yield* map.get).containers;
                assertDefined(opener);
                assert.deepStrictEqual(opener.controls[NEW]?.opens, Option.some(DIALOG));
                yield* map.modify(observing(Struct.assign(dialog, { opened: DateTime.add(dialog.at, { minutes: 2 }), at: DateTime.add(dialog.at, { minutes: 2 }) })));
                assert.strictEqual((yield* map.get).containers[LAYOUT], opener);
            }).pipe(Effect.scoped, Effect.provide(opened));
            assert.deepStrictEqual(yield* storedReads.pipe(Effect.provide(Layer.fresh(opened))), [
                { locator: DIALOG, last: instant(3) },
                { locator: LAYOUT, last: instant(0) },
            ]);
        }),
    );

    suite.effect.each([
        { name: 'a label stored as bare text', corrupt: (sql: SqlClient.SqlClient) => sql`UPDATE containers SET body = replace(body, '"label":{"text":"Apply"}', '"label":"Apply"') WHERE locator = ${DOCUMENT}` },
        { name: 'a container condition it does not hold', corrupt: (sql: SqlClient.SqlClient) => sql`UPDATE containers SET body = json_set(body, '$.container.readings[0].conditions[0]', 2) WHERE locator = ${DOCUMENT}` },
        { name: 'a control condition it does not hold', corrupt: (sql: SqlClient.SqlClient) => sql`UPDATE containers SET body = json_set(body, '$.controls.apply.presence.present[0]', 2) WHERE locator = ${DOCUMENT}` },
    ])(
        'drops a stored container with $name until it is read again',
        Effect.fnUntraced(function* ({ corrupt }) {
            const opened = yield* storageLayer;
            const present = [{ _tag: 'documents', held: true }] as const;
            const absent = [{ _tag: 'documents', held: false }] as const;
            const read = observation({ conditions: present, controls: { apply: BUTTON_SHAPE } });
            const missed = observation({ conditions: absent, at: 1, opened: 0 });
            const neighbor = observation({ container: LAYOUT });

            const storedMap = yield* Effect.gen(function* () {
                const sql = yield* SqlClient.SqlClient;
                const map = yield* InterfaceMaps.open(BUNDLE, 'en');
                yield* Effect.forEach([read, missed, neighbor], (each) => map.modify(observing(each)));
                yield* corrupt(sql);
                return yield* map.get;
            }).pipe(Effect.scoped, Effect.provide(opened));

            const stale = yield* InterfaceMaps.read(BUNDLE, 'en').pipe(Effect.provide(Layer.fresh(opened)));
            assert.deepStrictEqual(stale, new InterfaceMap({ application: storedMap.application, containers: Record.remove(storedMap.containers, DOCUMENT) }));

            const rewritten = yield* InterfaceMaps.open(BUNDLE, 'en').pipe(
                Effect.flatMap(({ modify }) => modify(observing(read))),
                Effect.andThen(InterfaceMaps.read(BUNDLE, 'en')),
                Effect.scoped,
                Effect.provide(Layer.fresh(opened)),
            );
            assert.deepStrictEqual(rewritten.containers[DOCUMENT]?.controls['apply']?.label, Option.some({ text: 'Apply' }));
            assert.deepStrictEqual(
                (yield* TestConsole.logLines).filter((line) => Predicate.isObject(line) && !Error.isError(line)),
                [{ bundle: BUNDLE, language: 'en', table: 'containers', locator: DOCUMENT }],
            );
        }),
    );

    suite.effect(
        'holds one map per application and language across its instances',
        Effect.fnUntraced(function* () {
            const folder = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const decodeInstance = Schema.decodeEffect(Instance.fields.instance);
            const [firstId, secondId, frenchId, unrelatedId] = yield* Effect.all([decodeInstance('101@1001'), decodeInstance('102@1002'), decodeInstance('103@1003'), decodeInstance('104@1004')]);
            const first = { instance: firstId, identifier: BUNDLE, language: 'en' };
            const second = { ...first, instance: secondId };
            const french = { ...first, instance: frenchId, language: 'fr' };
            const unrelated = { ...first, instance: unrelatedId, identifier: 'example.synthetic.other' };
            const observed = observation({ title: 'Settings of Alice Doe', controls: { [BUTTON]: BUTTON_SHAPE } });
            const different = observation({ container: LAYOUT, title: 'Separate language' });
            const delivered = yield* Deferred.make<void>();
            const observations = Stream.make(AutomationRpcs.Event.cases.observed.make({ ...first, user: OWNER, observation: observed }), AutomationRpcs.Event.cases.observed.make({ instance: firstId, language: 'en', user: OWNER, observation: observation({ container: 'unidentified' }) })).pipe(
                Stream.onEnd(Deferred.succeed(delivered, undefined)),
            );

            const maps = InterfaceMaps.layer({ folder }).pipe(Layer.provide(Layer.mock(AutomationClient, { ...unlisted, observations })));
            yield* Effect.gen(function* () {
                const store = yield* InterfaceMaps;
                yield* Deferred.await(delivered);
                const english = (yield* store.read(BUNDLE))['en'];
                assertDefined(english);
                assert.deepStrictEqual(
                    Record.map(english.containers, ({ container }) => container.title),
                    { [DOCUMENT]: Option.some('Settings of <private>') },
                );

                yield* store.use(first, ({ modify }) => modify(observing(Struct.assign(observed, { at: DateTime.add(observed.at, { seconds: 10 }) }))));
                const shared = yield* store.use(second, Struct.get('get'));
                assert.deepStrictEqual(Record.keys(shared.containers), [DOCUMENT]);
                assert.deepStrictEqual(shared.containers[DOCUMENT]?.container.stats.last, DateTime.makeUnsafe(START + 10_000));
                assert.deepStrictEqual(yield* store.use(french, Struct.get('get')), InterfaceMap.empty);
                assert.deepStrictEqual(yield* store.use(unrelated, Struct.get('get')), InterfaceMap.empty);

                yield* store.use(french, ({ modify }) => modify(observing(different)));
                assert.deepStrictEqual(
                    Record.map(yield* store.read(BUNDLE), (map) => Record.keys(map.containers)),
                    { en: [DOCUMENT], fr: [LAYOUT] },
                );
            }).pipe(Effect.provide(maps));
        }),
    );

    suite.effect(
        'stores the controls of a window as the server states them, a shortcut no key can type included',
        Effect.fnUntraced(function* () {
            const pushes = yield* Effect.forEach(messages.pushes.filter(Predicate.isTagged('observed')), (push) => decodePush(push));
            const delivered = yield* Deferred.make<void>();
            const storage = yield* storageLayer;
            const observations = Stream.fromIterable(pushes).pipe(Stream.onEnd(Deferred.succeed(delivered, undefined)));
            const maps = InterfaceMaps.layerNoDeps().pipe(Layer.provide(Layer.mock(AutomationClient, { ...unlisted, observations })), Layer.provide(storage));
            yield* Effect.provide(Deferred.await(delivered), maps);
            const stored = yield* InterfaceMaps.read('com.apple.TextEdit', 'en').pipe(Effect.provide(Layer.fresh(storage)));
            assert.deepStrictEqual<unknown>(
                Record.values(stored.containers).flatMap(({ controls }) => Record.values(controls).map(({ role, shortcut, options }) => [role, shortcut, options])),
                [
                    ['AXButton', Option.some({ key: 65_535, modifiers: ['command'] }), Option.none()],
                    ['AXCheckBox', Option.some({ key: 65_535, modifiers: [] }), Option.none()],
                    ['AXPopUpButton', Option.none(), Option.some(['Inches', 'Millimeters'])],
                ],
            );
        }),
    );

    suite.effect(
        'finds every container of an application that states no build, while it runs and after a restart',
        Effect.fnUntraced(function* () {
            const watched = { instance: yield* Schema.decodeEffect(Instance.fields.instance)('101@1001'), identifier: BUNDLE, language: 'en' };
            const storage = yield* storageLayer;
            const maps = InterfaceMaps.layerNoDeps().pipe(Layer.provide(Layer.mock(AutomationClient, { ...unlisted, observations: Stream.never })), Layer.provide(storage));
            const coverage = InterfaceMaps.use(({ read }) => Effect.map(read(BUNDLE), (byLanguage) => Record.map(byLanguage, (map) => [map.coverage.containers, map.application.builds])));
            const live = yield* InterfaceMaps.use(({ use }) => Effect.forEach(newDocument, (read) => use(watched, ({ modify }) => modify(observing(Struct.assign(read, { build: Option.none<string>() })))))).pipe(Effect.andThen(coverage), Effect.provide(maps));
            const restarted = yield* Effect.provide(coverage, Layer.fresh(maps));
            assert.deepStrictEqual<unknown>([live, restarted], Array.replicate({ en: [{ window: 1, dialog: 1 }, []] }, 2));
        }),
    );

    suite.effect(
        'reads a map from its database again once the process it was held for has exited',
        Effect.fnUntraced(function* () {
            const decodeInstance = Schema.decodeEffect(Instance.fields.instance);
            const [exiting, replacement, exited, retired] = yield* Effect.all([decodeInstance('101@1001'), decodeInstance('101@2002'), Deferred.make<void>(), Deferred.make<void>()]);
            const departure = Stream.fromEffect(Effect.as(Deferred.await(exited), Option.none())).pipe(Stream.ensuring(Deferred.succeed(retired, undefined)));
            const follow = (instance: Instance['instance']) => (instance === exiting ? departure : Stream.never);
            const maps = InterfaceMaps.layerNoDeps().pipe(Layer.provide(Layer.mock(AutomationClient, { ...unlisted, follow, observations: Stream.never })), Layer.provideMerge(yield* storageLayer));
            yield* Effect.gen(function* () {
                const [store, sql] = yield* Effect.all([InterfaceMaps, SqlClient.SqlClient]);
                const application = { identifier: BUNDLE, language: 'en' };
                const read = Effect.map(store.use({ ...application, instance: replacement }, Struct.get('get')), ({ containers }) => Record.keys(containers));
                yield* store.use({ ...application, instance: exiting }, ({ modify }) => modify(observing(observation())));
                yield* sql`DELETE FROM containers`;
                yield* Deferred.succeed(exited, undefined);
                yield* Deferred.await(retired);
                assert.deepStrictEqual(yield* read, []);
            }).pipe(Effect.provide(maps));
        }),
    );

    suite.effect(
        'opens a map again after an open that failed in the database its caller gave',
        Effect.fnUntraced(function* () {
            const watched = { instance: yield* Schema.decodeEffect(Instance.fields.instance)('101@1001'), identifier: BUNDLE, language: 'en' };
            const maps = InterfaceMaps.layerNoDeps().pipe(Layer.provide(Layer.mock(AutomationClient, { ...unlisted, observations: Stream.never })), Layer.provideMerge(yield* storageLayer));
            yield* Effect.gen(function* () {
                const [store, sql] = yield* Effect.all([InterfaceMaps, SqlClient.SqlClient]);
                yield* sql`ALTER TABLE containers RENAME TO hidden`;
                yield* Effect.flip(store.use(watched, Struct.get('get')));
                yield* sql`ALTER TABLE hidden RENAME TO containers`;
                assert.deepStrictEqual(yield* store.use(watched, Struct.get('get')), InterfaceMap.empty);
                yield* store.use(watched, ({ modify }) => modify(observing(observation({ controls: { [BUTTON]: BUTTON_SHAPE } }))));
                assert.deepStrictEqual(yield* storedReads, [{ locator: DOCUMENT, last: instant(0) }]);
            }).pipe(Effect.provide(maps));
        }),
    );
});
