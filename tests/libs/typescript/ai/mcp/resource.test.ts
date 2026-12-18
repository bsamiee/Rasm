import { assert, describe, it } from '@effect/vitest';
import { Resource } from '@rasm/mcp/resource';
import { Array, Cause, Duration, Effect, FiberDiagnostics, Filter, Layer, Number, Queue, Ref, Schema, Stream, SubscriptionRef } from 'effect';
import { McpSchema, McpServer, type McpTest } from 'effect/ai';
import { TestClock } from 'effect/testing';
import { Fixtures } from '#/conformance-server';

// --- [CONSTANTS] -----------------------------------------------------------------------

const URIS = { alpha: 'test://template/alpha/data', beta: 'test://template/beta/data', opal: 'test://template/opal/data', watched: 'test://watched-resource' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Updated = Schema.Struct({ method: Schema.Literal('notifications/resources/updated'), payload: Schema.Struct({ uri: Schema.String }) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const updated = (client: McpTest.Client, until: string) =>
    Stream.fromQueue(client.notifications).pipe(
        Stream.filterMap(Filter.fromPredicateOption(Schema.decodeUnknownOption(Updated))),
        Stream.map(({ payload }) => payload.uri),
        Stream.takeUntil((uri) => uri === until),
        Stream.runCollect,
        Effect.timeoutOrElse({ duration: Fixtures.SETTLED, orElse: () => Effect.fail(new Cause.UnknownError(until, `no resources/updated notification names ${until} after ${Duration.format(Fixtures.SETTLED)}`)) }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('resources of the server', () => {
    it.live(
        'completes a template argument with only the values matching the typed text, the value it starts first, and their count as total',
        Effect.fnUntraced(function* () {
            const { client } = yield* Fixtures.connected(Layer.empty);
            const { completion } = yield* client.complete({ ref: { type: 'ref/resource', uri: 'test://template/{id}/data' }, argument: { name: 'id', value: 'al' } });
            assert.deepStrictEqual([completion.values, completion.total], [['alpha', 'opal'], 2]);
        }),
    );

    it.live(
        'notifies a subscriber of a resource it never read with its URI when the value of the resource changes',
        Effect.fnUntraced(function* () {
            const { probe, client } = yield* Fixtures.connected(Layer.empty);
            yield* client.subscribe({ uri: URIS.watched });
            yield* SubscriptionRef.set(probe.watched, 'moved');
            assert.deepStrictEqual(yield* updated(client, URIS.watched), [URIS.watched]);
        }),
    );

    it.effect(
        'notifies the URI of each read template entry whose value changed, never one whose value held',
        Effect.fnUntraced(function* () {
            const diagnostics = yield* FiberDiagnostics.make();
            yield* Effect.gen(function* () {
                const { probe, client } = yield* Fixtures.connected(Layer.empty);
                yield* Effect.forEach([URIS.alpha, URIS.beta, URIS.opal], (uri) => Effect.andThen(client.subscribe({ uri }), client.readResource({ uri })), { discard: true });
                yield* FiberDiagnostics.settle(diagnostics);
                const changed = Effect.map(Queue.clear(client.notifications), Array.filterMap(Filter.fromPredicateOption(Schema.decodeUnknownOption(Updated))));
                assert.deepStrictEqual(yield* changed, []);
                yield* SubscriptionRef.set(probe.versions, { alpha: 1 });
                yield* FiberDiagnostics.settle(diagnostics);
                assert.deepStrictEqual(yield* changed, [{ method: 'notifications/resources/updated', payload: { uri: URIS.alpha } }]);
                yield* SubscriptionRef.set(probe.versions, { alpha: 1, opal: 1 });
                yield* FiberDiagnostics.settle(diagnostics);
                assert.deepStrictEqual(yield* changed, [{ method: 'notifications/resources/updated', payload: { uri: URIS.opal } }]);
            }).pipe(Effect.scoped, Effect.withSupervisor(diagnostics));
            assert.deepStrictEqual(yield* FiberDiagnostics.snapshot(diagnostics), []);
        }),
    );
});

describe('resource and prompt contracts', () => {
    it.live(
        'encodes the binary payload as bytes and the structured template payload as JSON with the selected identifier',
        Effect.fnUntraced(function* () {
            const { client } = yield* Fixtures.connected(Layer.empty);
            const [binary, templated] = yield* Effect.all([client.readResource({ uri: 'test://static-binary' }), client.readResource({ uri: URIS.opal })]);
            assert.deepStrictEqual(binary.contents, [{ uri: 'test://static-binary', mimeType: 'image/png', blob: Uint8Array.fromBase64(Fixtures.PNG) }]);
            const [content] = templated.contents;
            const text = yield* Schema.decodeUnknownEffect(McpSchema.TextResourceContents)(content);
            const json = yield* Schema.decodeEffect(Schema.fromJsonString(Schema.Json))(text.text);
            assert.deepStrictEqual([text.uri, text.mimeType, json], [URIS.opal, 'application/json', { id: 'opal', templateTest: true, data: 'Data for ID: opal', version: 0 }]);
        }),
    );

    it.live(
        'completes dependent template arguments from context and ranks prompt completions by typed text',
        Effect.fnUntraced(function* () {
            const registrations = Layer.effectDiscard(
                Effect.gen(function* () {
                    yield* Resource.register`group/${McpSchema.param('group', Schema.Int)}/item/${McpSchema.param('name', Schema.String)}`({
                        name: 'group item',
                        schema: Schema.String,
                        changes: Stream.empty,
                        completion: { name: (_, given) => Effect.succeed(given.group === 7 ? ['fern', 'fig', 'pine'] : ['oak']) },
                        content: (_, group, name) => Effect.succeed(`${group}:${name}`),
                    });
                    yield* McpServer.registerPrompt({ name: 'choose', parameters: { name: Schema.String }, completion: { name: () => Effect.succeed(['pine', 'fig', 'fern']) }, content: ({ name }) => Effect.succeed(name) });
                }),
            );
            const { client } = yield* Fixtures.connected(registrations);
            const reference = { type: 'ref/resource', uri: 'test://group/{group}/item/{name}' } as const;
            const [selected, other, absent, prompt] = yield* Effect.all([
                client.complete({ ref: reference, argument: { name: 'name', value: 'f' }, context: { arguments: { group: '7' } } }),
                client.complete({ ref: reference, argument: { name: 'name', value: 'o' }, context: { arguments: { group: '8' } } }),
                client.complete({ ref: reference, argument: { name: 'name', value: 'f' } }),
                client.complete({ ref: { type: 'ref/prompt', name: 'choose' }, argument: { name: 'name', value: 'fi' } }),
            ]);
            assert.deepStrictEqual(
                [selected.completion, other.completion, absent.completion, prompt.completion],
                [
                    { values: ['fern', 'fig'], total: 2, hasMore: false },
                    { values: ['oak'], total: 1, hasMore: false },
                    { values: [], total: 0, hasMore: false },
                    { values: ['fig'], total: 1, hasMore: false },
                ],
            );
        }),
    );

    it.effect(
        'evicts a template entry when its content disappears and tracks it again only after a new read',
        Effect.fnUntraced(function* () {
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
            const { client } = yield* Fixtures.connected(registrations);
            const uri = 'test://sample/one';
            yield* client.subscribe({ uri });
            const initial = yield* client.readResource({ uri });
            assert.deepStrictEqual(initial.contents, [{ uri, text: 'one' }]);
            yield* TestClock.adjust('1 second');
            yield* SubscriptionRef.set(present, false);
            assert.deepStrictEqual(yield* updated(client, uri), [uri]);
            const gone = yield* Ref.get(reads);
            yield* SubscriptionRef.set(present, true);
            yield* TestClock.adjust('1 second');
            assert.strictEqual(yield* Ref.get(reads), gone);
            assert.deepStrictEqual((yield* client.readResource({ uri })).contents, [{ uri, text: 'one' }]);
            assert.strictEqual(yield* Ref.get(reads), gone + 1);
        }),
    );
});
