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
import { DateTime, Deferred, Effect, FileSystem, Layer, Option, Path, Predicate, Record, Schema, Stream, Struct } from 'effect';
import { SqlClient } from 'effect/sql';
import { TestConsole } from 'effect/testing';
import { SampleApplication } from '#/interface/sample-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const storedReads = Effect.flatMap(SqlClient.SqlClient, (sql) => sql`SELECT locator, body ->> '$.container.stats.last' AS last FROM containers ORDER BY locator`);
const observing = (read: InterfaceSnapshot) => (map: InterfaceMap) => map.observe(read, OWNER);

// --- [FIXTURES] ------------------------------------------------------------------------

const { BUNDLE, BUTTON, BUTTON_SHAPE, DIALOG, DOCUMENT, LAYOUT, NEW, OWNER, START, instant, newDocument, observation } = SampleApplication;
const storageLayer = Effect.map(Effect.all([FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped()), Path.Path]), ([folder, path]) => InterfaceMaps.database.layer(SqliteNode.layer({ filename: path.join(folder, 'map.sqlite') })));
const unlisted = { installed: { get: Effect.never, changes: Stream.never }, instances: { get: Effect.never, changes: Stream.never }, exit: () => Effect.never };

// --- [TESTS] ---------------------------------------------------------------------------

layer(nodeServicesLayer, { buildPerTest: true })('InterfaceMaps', (suite) => {
    suite.effect(
        'reads back on a second start every container the first start wrote',
        Effect.fnUntraced(function* () {
            const opened = yield* storageLayer;
            const written = yield* InterfaceMaps.open(BUNDLE, 'en').pipe(
                Effect.tap(({ modify }) => Effect.forEach(newDocument, (read) => modify(observing(read)))),
                Effect.flatMap(Struct.get('present')),
                Effect.scoped,
                Effect.provide(opened),
            );
            assert.deepStrictEqual(Record.keys(written.containers).toSorted(), [DIALOG, LAYOUT].toSorted());
            assert.deepStrictEqual(yield* InterfaceMaps.read(BUNDLE, 'en').pipe(Effect.provide(Layer.fresh(opened))), written);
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
                const { [LAYOUT]: opener } = (yield* map.present).containers;
                assertDefined(opener);
                assert.deepStrictEqual(opener.controls[NEW]?.opens, Option.some(DIALOG));
                yield* map.modify(observing(Struct.assign(dialog, { opened: DateTime.add(dialog.at, { minutes: 2 }), at: DateTime.add(dialog.at, { minutes: 2 }) })));
                assert.strictEqual((yield* map.present).containers[LAYOUT], opener);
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

            const written = yield* Effect.gen(function* () {
                const sql = yield* SqlClient.SqlClient;
                const map = yield* InterfaceMaps.open(BUNDLE, 'en');
                yield* Effect.forEach([read, missed, neighbor], (each) => map.modify(observing(each)));
                yield* corrupt(sql);
                return yield* map.present;
            }).pipe(Effect.scoped, Effect.provide(opened));

            const stale = yield* InterfaceMaps.read(BUNDLE, 'en').pipe(Effect.provide(Layer.fresh(opened)));
            assert.deepStrictEqual(stale, new InterfaceMap({ application: written.application, containers: Record.remove(written.containers, DOCUMENT) }));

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
                const shared = yield* store.use(second, Struct.get('present'));
                assert.deepStrictEqual(Record.keys(shared.containers), [DOCUMENT]);
                assert.deepStrictEqual(shared.containers[DOCUMENT]?.container.stats.last, DateTime.makeUnsafe(START + 10_000));
                assert.deepStrictEqual(yield* store.use(french, Struct.get('present')), InterfaceMap.empty);
                assert.deepStrictEqual(yield* store.use(unrelated, Struct.get('present')), InterfaceMap.empty);

                yield* store.use(french, ({ modify }) => modify(observing(different)));
                assert.deepStrictEqual(
                    Record.map(yield* store.read(BUNDLE), (map) => Record.keys(map.containers)),
                    { en: [DOCUMENT], fr: [LAYOUT] },
                );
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
                yield* Effect.flip(store.use(watched, Struct.get('present')));
                yield* sql`ALTER TABLE hidden RENAME TO containers`;
                assert.deepStrictEqual(yield* store.use(watched, Struct.get('present')), InterfaceMap.empty);
                yield* store.use(watched, ({ modify }) => modify(observing(observation({ controls: { [BUTTON]: BUTTON_SHAPE } }))));
                assert.deepStrictEqual(yield* storedReads, [{ locator: DOCUMENT, last: instant(0) }]);
            }).pipe(Effect.provide(maps));
        }),
    );
});
