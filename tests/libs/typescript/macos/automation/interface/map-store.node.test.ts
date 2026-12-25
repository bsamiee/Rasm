import { layer as nodeServicesLayer } from '@effect/platform-node/NodeServices';
import { assert, layer } from '@effect/vitest';
import { assertDefined } from '@effect/vitest/utils';
import { Catalog } from '@rasm/database/catalog';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import type { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { InterfaceMapStore } from '@rasm/macos-automation/interface/map-store.node';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import type { InterfaceObservation } from '@rasm/macos-automation/interface/observation';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { DateTime, Deferred, Effect, FileSystem, Layer, Option, Path, Predicate, Record, Result, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { SqlClient } from 'effect/sql';
import { TestConsole } from 'effect/testing';
import { LayoutApplication } from '#/interface/layout-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const storedReads = Effect.flatMap(SqlClient.SqlClient, (sql) => sql`SELECT locator, body ->> '$.container.stats.last' AS last FROM containers ORDER BY locator`);
const observing = (read: InterfaceObservation) => (map: InterfaceMap) => map.observe(read, OWNER);

// --- [FIXTURES] ------------------------------------------------------------------------

const { BUNDLE, BUTTON, BUTTON_SHAPE, DIALOG, DOCUMENT, LAYOUT, NEW, OWNER, START, instant, newDocument, observation } = LayoutApplication;
const storageLayer = Effect.map(Effect.all([FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped()), Path.Path]), ([folder, path]) => Catalog.layer(InterfaceMapStore.catalog, SqliteNode.layer({ filename: path.join(folder, 'map.sqlite') })));

// --- [TESTS] ---------------------------------------------------------------------------

layer(nodeServicesLayer, { buildPerTest: true })('InterfaceMapStore', (suite) => {
    suite.effect(
        'reads back on a second start every container the first start wrote',
        Effect.fnUntraced(function* () {
            const opened = yield* storageLayer;
            const written = yield* InterfaceMapStore.open(BUNDLE, 'en').pipe(
                Effect.tap(({ modify }) => Effect.forEach(newDocument, (read) => modify(observing(read)))),
                Effect.flatMap(Struct.get('present')),
                Effect.scoped,
                Effect.provide(opened),
            );
            assert.deepStrictEqual(Record.keys(written.containers).toSorted(), [DIALOG, LAYOUT].toSorted());
            assert.deepStrictEqual(yield* InterfaceMapStore.read(BUNDLE, 'en').pipe(Effect.provide(Layer.fresh(opened))), written);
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
                const map = yield* InterfaceMapStore.open(BUNDLE, 'en');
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
        { name: 'a container condition it does not hold', corrupt: (sql: SqlClient.SqlClient) => sql`UPDATE containers SET body = json_set(body, '$.container.scopes[0].atoms[0]', 2) WHERE locator = ${DOCUMENT}` },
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
                const map = yield* InterfaceMapStore.open(BUNDLE, 'en');
                yield* Effect.forEach([read, missed, neighbor], (each) => map.modify(observing(each)));
                yield* corrupt(sql);
                return yield* map.present;
            }).pipe(Effect.scoped, Effect.provide(opened));

            const stale = yield* InterfaceMapStore.read(BUNDLE, 'en').pipe(Effect.provide(Layer.fresh(opened)));
            assert.deepStrictEqual(stale, new InterfaceMap({ application: written.application, containers: Record.remove(written.containers, DOCUMENT) }));

            const rewritten = yield* InterfaceMapStore.open(BUNDLE, 'en').pipe(
                Effect.flatMap(({ modify }) => modify(observing(read))),
                Effect.andThen(InterfaceMapStore.read(BUNDLE, 'en')),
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
            const observed = observation({ controls: { [BUTTON]: BUTTON_SHAPE } });
            const different = observation({ container: LAYOUT, title: 'Separate language' });
            const running = yield* SubscriptionRef.make<readonly Instance[]>(
                [first, second, french, unrelated].map((watched) => Instance.make({ ...watched, url: new URL('file:///Synthetic.app'), state: { _tag: 'running', active: false, status: { _tag: 'responding' }, windows: [] }, listeningPorts: Result.succeed([]) })),
            );
            const installed = yield* SubscriptionRef.make<typeof Installation.Listing.Type>({ installations: [], unreadable: [] });
            const delivered = yield* Deferred.make<void>();
            const observations = Stream.make(AutomationRpcs.Event.cases.observed.make({ instance: firstId, identifier: BUNDLE, language: 'en', observation: observed }), AutomationRpcs.Event.cases.observed.make({ instance: firstId, language: 'en', observation: observation({ container: 'unidentified' }) })).pipe(
                Stream.onEnd(Deferred.succeed(delivered, undefined)),
            );

            const maps = InterfaceMapStore.layer(folder, OWNER).pipe(Layer.provide(Layer.mock(AutomationClient, { running, installed, observations })));
            yield* Effect.gen(function* () {
                const store = yield* InterfaceMapStore;
                yield* Deferred.await(delivered);
                const english = (yield* store.read(BUNDLE))['en'];
                assertDefined(english);
                assert.deepStrictEqual(Record.keys(english.containers), [DOCUMENT]);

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
        'opens the map of an instance again after an open that failed',
        Effect.fnUntraced(function* () {
            const [folder, path, instance] = yield* Effect.all([FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped()), Path.Path, Schema.decodeEffect(Instance.fields.instance)('101@1001')]);
            const database = Catalog.layer(InterfaceMapStore.catalog, SqliteNode.layer({ filename: path.join(folder, 'map.sqlite') }));
            const watched = { instance, identifier: BUNDLE, language: 'en' };
            const [running, installed] = yield* Effect.all([SubscriptionRef.make<readonly Instance[]>([]), SubscriptionRef.make<typeof Installation.Listing.Type>({ installations: [], unreadable: [] })]);
            yield* Effect.gen(function* () {
                const store = yield* InterfaceMapStore;
                yield* SqlClient.SqlClient.use((sql) => sql`ALTER TABLE containers RENAME TO hidden`).pipe(Effect.provide(Layer.fresh(database)));
                yield* Effect.flip(store.use(watched, Struct.get('present')));
                yield* SqlClient.SqlClient.use((sql) => sql`ALTER TABLE hidden RENAME TO containers`).pipe(Effect.provide(Layer.fresh(SqliteNode.layer({ filename: path.join(folder, 'map.sqlite') }))));
                assert.deepStrictEqual(yield* store.use(watched, Struct.get('present')), InterfaceMap.empty);
            }).pipe(Effect.provide(InterfaceMapStore.layer(folder, OWNER).pipe(Layer.provide(Layer.mock(AutomationClient, { running, installed, observations: Stream.never })))));
        }),
    );
});
