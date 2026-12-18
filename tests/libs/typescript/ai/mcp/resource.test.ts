import { assert, describe, it } from '@effect/vitest';
import { Resource } from '@rasm/mcp/resource';
import { Array, Cause, Effect, Filter, Layer, Number, Queue, Ref, Schema, Stream, SubscriptionRef } from 'effect';
import { McpSchema, McpServer, type McpTest } from 'effect/ai';
import { SampleServer } from '#/sample-server';

// --- [CONSTANTS] -----------------------------------------------------------------------

const URIS = { alpha: 'test://template/alpha/data', beta: 'test://template/beta/data', opal: 'test://template/opal/data', watched: 'test://watched-resource' } as const;
const Siblings = new Map([
    [undefined, ['fallback']],
    [7, ['fern', 'fig', 'pine']],
    [8, ['oak']],
]);

// --- [MODELS] --------------------------------------------------------------------------

const Updated = Schema.Struct({ method: Schema.Literal('notifications/resources/updated'), payload: Schema.Struct({ uri: Schema.String }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const updated = (client: McpTest.Client, until: string) =>
    Stream.fromQueue(client.notifications).pipe(
        Stream.filterMap(Filter.fromPredicateOption(Schema.decodeUnknownOption(Updated))),
        Stream.map(({ payload }) => payload.uri),
        Stream.takeUntil((uri) => uri === until),
        Stream.runCollect,
        (uris) => SampleServer.awaited(uris, `no resources/updated notification names ${until}`),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('resources of the server', () => {
    it.live(
        'completes a template argument with only the values matching the typed text, the value it starts first, and their count as total',
        Effect.fnUntraced(function* () {
            const { client } = yield* SampleServer.connect();
            const { completion } = yield* client.complete({ ref: { type: 'ref/resource', uri: 'test://template/{id}/data' }, argument: { name: 'id', value: 'al' } });
            assert.deepStrictEqual([completion.values, completion.total], [['alpha', 'opal'], 2]);
        }),
    );

    it.live(
        'notifies a subscriber of a resource it never read with its URI when the value of the resource changes',
        Effect.fnUntraced(function* () {
            const { probe, client } = yield* SampleServer.connect();
            yield* client.subscribe({ uri: URIS.watched });
            yield* SubscriptionRef.set(probe.watched, 'moved');
            assert.deepStrictEqual(yield* updated(client, URIS.watched), [URIS.watched]);
        }),
    );

    it.effect('notifies the URI of each read template entry whose value changed, never one whose value held', () =>
        SampleServer.supervised(
            Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
                const { probe, client } = yield* SampleServer.connect();
                yield* Effect.forEach([URIS.alpha, URIS.beta, URIS.opal], (uri) => Effect.andThen(client.subscribe({ uri }), client.readResource({ uri })), { discard: true });
                yield* settle;
                const changed = Effect.map(Queue.clear(client.notifications), Array.filterMap(Filter.fromPredicateOption(Schema.decodeUnknownOption(Updated))));
                assert.deepStrictEqual(yield* changed, []);
                yield* SubscriptionRef.set(probe.versions, { alpha: 1 });
                yield* settle;
                assert.deepStrictEqual(yield* changed, [{ method: 'notifications/resources/updated', payload: { uri: URIS.alpha } }]);
                yield* SubscriptionRef.set(probe.versions, { alpha: 1, opal: 1 });
                yield* settle;
                assert.deepStrictEqual(yield* changed, [{ method: 'notifications/resources/updated', payload: { uri: URIS.opal } }]);
            }),
        ),
    );
});

describe('resource and prompt contracts', () => {
    it.live(
        'encodes a binary payload as bytes and a structured template payload as JSON with the selected identifier',
        Effect.fnUntraced(function* () {
            const { client } = yield* SampleServer.connect();
            const [binary, templated] = yield* Effect.all([client.readResource({ uri: 'test://static-binary' }), client.readResource({ uri: URIS.opal })]);
            assert.deepStrictEqual(binary.contents, [{ uri: 'test://static-binary', mimeType: 'image/png', blob: Uint8Array.fromBase64(SampleServer.PNG) }]);
            const [content] = templated.contents;
            const text = yield* Schema.decodeUnknownEffect(McpSchema.TextResourceContents)(content);
            const json = yield* Schema.decodeEffect(Schema.fromJsonString(Schema.Json))(text.text);
            assert.deepStrictEqual([text.uri, text.mimeType, json], [URIS.opal, 'application/json', { id: 'opal', templateTest: true, data: 'Data for ID: opal', version: 0 }]);
        }),
    );

    it.live(
        'lists a structured resource as JSON under the description of its schema, and a text resource with no media type of its own',
        Effect.fnUntraced(function* () {
            const registrations = Layer.effectDiscard(
                Effect.gen(function* () {
                    yield* Resource.register({ name: 'described-json', schema: Schema.Struct({ count: Schema.Int }).annotate({ description: 'Described count' }), changes: Stream.empty, content: Effect.succeed({ count: 3 }) });
                    yield* Resource.register({ name: 'plain-text', schema: Schema.String, changes: Stream.empty, content: Effect.succeed('raw') });
                }),
            );
            const { client } = yield* SampleServer.connect(registrations);
            const listed = yield* client.listResources();
            const described = listed.resources.find(({ uri }) => uri === 'test://described-json');
            const plain = listed.resources.find(({ uri }) => uri === 'test://plain-text');
            assert.deepStrictEqual([described?.mimeType, described?.description, plain?.mimeType], ['application/json', 'Described count', undefined]);
        }),
    );

    it.live(
        'completes a template argument from the decoded arguments beside it, a malformed one read as absent',
        Effect.fnUntraced(function* () {
            const registrations = Layer.effectDiscard(
                Resource.register`group/${McpSchema.param('group', Schema.Int)}/item/${McpSchema.param('name', Schema.String)}`({
                    name: 'group item',
                    schema: Schema.String,
                    changes: Stream.empty,
                    completion: { name: (_, given) => Effect.succeed(Siblings.get(given.group) ?? []) },
                    content: (_, group, name) => Effect.succeed(`${group}:${name}`),
                }),
            );
            const { client } = yield* SampleServer.connect(registrations);
            const reference = { type: 'ref/resource', uri: 'test://group/{group}/item/{name}' } as const;
            const [selected, other, malformed, absent] = yield* Effect.all([
                client.complete({ ref: reference, argument: { name: 'name', value: 'f' }, context: { arguments: { group: '7' } } }),
                client.complete({ ref: reference, argument: { name: 'name', value: 'o' }, context: { arguments: { group: '8' } } }),
                client.complete({ ref: reference, argument: { name: 'name', value: 'f' }, context: { arguments: { group: 'not-an-int' } } }),
                client.complete({ ref: reference, argument: { name: 'name', value: 'f' } }),
            ]);
            assert.deepStrictEqual(
                [selected.completion, other.completion, malformed.completion, absent.completion],
                [
                    { values: ['fern', 'fig'], total: 2, hasMore: false },
                    { values: ['oak'], total: 1, hasMore: false },
                    { values: ['fallback'], total: 1, hasMore: false },
                    { values: ['fallback'], total: 1, hasMore: false },
                ],
            );
        }),
    );

    it.live(
        'completes a prompt argument with only the values matching the typed text',
        Effect.fnUntraced(function* () {
            const { client } = yield* SampleServer.connect(Layer.effectDiscard(McpServer.registerPrompt({ name: 'choose', parameters: { name: Schema.String }, completion: { name: () => Effect.succeed(['pine', 'fig', 'fern']) }, content: ({ name }) => Effect.succeed(name) })));
            const { completion } = yield* client.complete({ ref: { type: 'ref/prompt', name: 'choose' }, argument: { name: 'name', value: 'fi' } });
            assert.deepStrictEqual(completion, { values: ['fig'], total: 1, hasMore: false });
        }),
    );

    it.effect('evicts a template entry when its content disappears and tracks it again only after a new read', () =>
        SampleServer.supervised(
            Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
                const [present, reads] = yield* Effect.all([SubscriptionRef.make(true), Ref.make(0)]);
                const registrations = Layer.effectDiscard(
                    Resource.register`sample/${McpSchema.param('id', Schema.String)}`({
                        name: 'sample',
                        schema: Schema.String,
                        changes: SubscriptionRef.changes(present),
                        content: (_, id) =>
                            Ref.update(reads, Number.increment).pipe(
                                Effect.andThen(SubscriptionRef.get(present)),
                                Effect.flatMap((exists) => (exists ? Effect.succeed(id) : Effect.fail(new Cause.NoSuchElementError()))),
                            ),
                    }),
                );
                const { client } = yield* SampleServer.connect(registrations);
                const uri = 'test://sample/one';
                yield* client.subscribe({ uri });
                const initial = yield* client.readResource({ uri });
                assert.deepStrictEqual(initial.contents, [{ uri, text: 'one' }]);
                yield* settle;
                yield* SubscriptionRef.set(present, false);
                assert.deepStrictEqual(yield* updated(client, uri), [uri]);
                const gone = yield* Ref.get(reads);
                yield* SubscriptionRef.set(present, true);
                yield* settle;
                assert.strictEqual(yield* Ref.get(reads), gone);
                assert.deepStrictEqual((yield* client.readResource({ uri })).contents, [{ uri, text: 'one' }]);
                assert.strictEqual(yield* Ref.get(reads), gone + 1);
            }),
        ),
    );
});
