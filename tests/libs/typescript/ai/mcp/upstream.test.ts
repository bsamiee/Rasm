import { layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { assert, describe, it } from '@effect/vitest';
import { Upstream } from '@rasm/mcp/client/upstream';
import { Server } from '@rasm/mcp/server';
import { Array, Cause, Duration, Effect, FiberDiagnostics, Layer, MutableRef, Number, Option, Queue, Ref, Result, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { McpProtocol, type McpTest } from 'effect/ai';
import { FetchHttpClient } from 'effect/http';
import { Fixtures } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROTOCOL = McpProtocol.v2025_11_25;
const CHANGED = ['notifications/tools/list_changed', 'notifications/resources/list_changed', 'notifications/prompts/list_changed'] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Echoed = Schema.Struct({ echoed: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const echoed = ({ structuredContent }: { readonly structuredContent?: unknown }) => Schema.decodeUnknownOption(Echoed)(structuredContent);

const heard = (client: McpTest.Client) => Effect.map(Queue.clear(client.notifications), (notifications) => Array.dedupe(Array.map(notifications, Struct.get('method'))).toSorted());
const listed = (client: McpTest.Client) =>
    Effect.all([
        Effect.map(Fixtures.names(client), Array.contains('echo')),
        Effect.map(client.listResources(), ({ resources }) => resources.some(({ uri }) => uri === 'upstream://note')),
        Effect.map(client.listResourceTemplates(), ({ resourceTemplates }) => resourceTemplates.some(({ name }) => name === 'item')),
        Effect.map(client.listPrompts(), ({ prompts }) => prompts.some(({ name }) => name === 'greet')),
    ]);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe.each([McpProtocol.v2025_11_25, McpProtocol.v2026_07_28])('upstream speaking $protocolVersion', (protocol) => {
    it.live(
        'forwards the tool arguments and result with the outer issued handle',
        Effect.fnUntraced(function* () {
            const { client } = yield* Fixtures.proxied(protocol);
            const called = yield* client.callTool({ name: 'echo', arguments: { value: 'hi' } });
            yield* Effect.fromOption(Fixtures.issued(Fixtures.lines(called)[0]));
            assert.deepStrictEqual([called.isError, echoed(called)], [false, Option.some({ echoed: 'hi' })]);
        }),
    );

    it.live(
        'forwards static and templated resource reads under their requested URI',
        Effect.fnUntraced(function* () {
            const { client } = yield* Fixtures.proxied(protocol);
            const read = yield* Effect.forEach(['upstream://note', 'upstream://items/apple', 'upstream://files/docs/guide.md'], (uri) => client.readResource({ uri }));
            assert.deepStrictEqual(
                Array.map(Array.flatMap(read, Struct.get('contents')), (content) => [content.uri, 'text' in content ? content.text : undefined]),
                [
                    ['upstream://note', 'upstream note'],
                    ['upstream://items/apple', 'item apple'],
                    ['upstream://files/docs/guide.md', 'file upstream://files/docs/guide.md'],
                ],
            );
        }),
    );

    it.live(
        'forwards template and prompt completions and the prompt argument',
        Effect.fnUntraced(function* () {
            const { client } = yield* Fixtures.proxied(protocol);
            const completed = yield* Effect.all([
                client.complete({ ref: { type: 'ref/resource', uri: 'upstream://items/{id}' }, argument: { name: 'id', value: 'ap' } }),
                client.complete({ ref: { type: 'ref/resource', uri: 'upstream://files/{+path}' }, argument: { name: 'path', value: 'gu' } }),
                client.complete({ ref: { type: 'ref/prompt', name: 'greet' }, argument: { name: 'who', value: 'wo' } }),
            ]);
            const greeted = yield* client.getPrompt({ name: 'greet', arguments: { who: 'there' } });
            assert.deepStrictEqual(
                Array.map(completed, ({ completion }) => completion.values.toSorted()),
                [['apple', 'apricot'], ['docs/guide.md'], ['world']],
            );
            assert.deepStrictEqual(greeted.messages, [{ role: 'user', content: { type: 'text', text: 'hello there' } }]);
        }),
    );
});

describe('upstream session', () => {
    it.live(
        'prefixes tool and prompt names, filters non-tool entries, and invokes the selected upstream hook before each call',
        Effect.fnUntraced(function* () {
            const calls = yield* Ref.make(0);
            const { client } = yield* Fixtures.proxied(PROTOCOL, {
                prefix: 'remote_',
                filters: { tools: { deny: ['secret'] }, resources: { deny: ['upstream://extra-note'] }, templates: { deny: ['upstream://files/{+path}'] }, prompts: { deny: ['farewell'] } },
                onCall: Ref.update(calls, Number.increment),
            });
            const [tools, resources, templates, prompts] = yield* Effect.all([Fixtures.names(client), client.listResources(), client.listResourceTemplates(), client.listPrompts()]);
            assert.deepStrictEqual(
                [
                    tools.filter((name) => name.startsWith('remote_')).toSorted(),
                    resources.resources.filter(({ uri }) => uri.startsWith('upstream://')).map(Struct.get('uri')),
                    templates.resourceTemplates.filter(({ uriTemplate }) => uriTemplate.startsWith('upstream://')).map(Struct.get('uriTemplate')),
                    prompts.prompts.map(Struct.get('name')),
                    yield* Ref.get(calls),
                ],
                [['remote_echo', 'remote_ephemeral', 'remote_test_simple_text'], ['upstream://note'], ['upstream://items/{id}'], ['remote_greet'], 0],
            );
            const result = yield* client.callTool({ name: 'remote_echo', arguments: { value: 'prefixed' } });
            assert.deepStrictEqual([echoed(result), yield* Ref.get(calls)], [Option.some({ echoed: 'prefixed' }), 1]);
            const prompt = yield* client.getPrompt({ name: 'remote_greet', arguments: { who: 'reader' } });
            assert.deepStrictEqual(prompt.messages, [{ role: 'user', content: { type: 'text', text: 'hello reader' } }]);
            assert.strictEqual(yield* Ref.get(calls), 1);
        }),
    );

    it.live.each([
        { label: 'no filter', filter: {}, listed: ['echo', 'secret'], secret: Option.some('secret') },
        { label: 'denied name', filter: { deny: ['secret'] }, listed: ['echo'], secret: -32_602 },
        { label: 'allowed pattern', filter: { allow: [/^ec/u] }, listed: ['echo'], secret: -32_602 },
        { label: 'denied pattern over allowed name', filter: { allow: ['echo', 'secret'], deny: [/^s/u] }, listed: ['echo'], secret: -32_602 },
    ] as const)(
        'lists the upstream tools its filter admits under $label, and answers a call to the tool secret with what its filter allows',

        Effect.fnUntraced(function* ({ filter, listed: admitted, secret }) {
            const { client } = yield* Fixtures.proxied(PROTOCOL, { filters: { tools: filter } });
            const shown = yield* Fixtures.names(client);
            const answer = yield* Effect.result(client.callTool({ name: 'secret', arguments: {} }));
            assert.deepStrictEqual([Array.filter(shown, (name) => name === 'echo' || name === 'secret').toSorted(), Result.match(answer, { onFailure: Struct.get('code'), onSuccess: (result) => Array.last(Fixtures.lines(result)) })], [admitted, secret]);
        }),
    );

    it.live(
        'answers a tool sharing a name with a tool of the server from the server, never the upstream',
        Effect.fnUntraced(function* () {
            const { client } = yield* Fixtures.proxied(PROTOCOL);
            assert.deepStrictEqual(Array.last(Fixtures.lines(yield* client.callTool({ name: 'test_simple_text', arguments: {} }))), Option.some(Fixtures.TEXT));
        }),
    );

    it.effect(
        'hides the tool, resource, template, and prompt an upstream offers while it is absent, with each kind of list_changed, and lists them again when it returns',
        Effect.fnUntraced(function* () {
            const diagnostics = yield* FiberDiagnostics.make();
            yield* Effect.gen(function* () {
                const present = yield* SubscriptionRef.make(true);
                const { client } = yield* Fixtures.proxied(PROTOCOL, { presence: SubscriptionRef.changes(present) });
                assert.deepStrictEqual(yield* listed(client), [true, true, true, true]);
                yield* FiberDiagnostics.settle(diagnostics);
                yield* heard(client);
                yield* SubscriptionRef.set(present, false);
                yield* FiberDiagnostics.settle(diagnostics);
                assert.deepStrictEqual([yield* heard(client), yield* listed(client)], [CHANGED.toSorted(), [false, false, false, false]]);
                yield* SubscriptionRef.set(present, true);
                yield* FiberDiagnostics.settle(diagnostics);
                assert.deepStrictEqual([yield* heard(client), yield* listed(client)], [CHANGED.toSorted(), [true, true, true, true]]);
            }).pipe(Effect.scoped, Effect.withSupervisor(diagnostics));
            assert.deepStrictEqual(yield* FiberDiagnostics.snapshot(diagnostics), []);
        }),
    );

    it.live(
        'reconnects with the current header and answers the call when the upstream refuses the old token with 401',
        Effect.fnUntraced(function* () {
            const { client, token, rejected } = yield* Fixtures.proxied(PROTOCOL);
            MutableRef.set(token, 'second');
            const called = yield* client.callTool({ name: 'echo', arguments: { value: 'again' } });
            assert.deepStrictEqual([echoed(called), MutableRef.get(rejected) > 0], [Option.some({ echoed: 'again' }), true]);
        }),
    );

    it.live(
        'opens a new session and answers the call when the upstream restarted and no longer holds its session',
        Effect.fnUntraced(function* () {
            const { client, restart, stale } = yield* Fixtures.proxied(PROTOCOL);
            yield* restart;
            assert.deepStrictEqual([echoed(yield* client.callTool({ name: 'echo', arguments: { value: 'after' } })), MutableRef.get(stale) > 0], [Option.some({ echoed: 'after' }), true]);
        }),
    );

    it.live(
        'refreshes a stale upstream tool listing after an invalid-parameters response',
        Effect.fnUntraced(function* () {
            const { client, available, invalidCalls } = yield* Fixtures.proxied(McpProtocol.v2026_07_28);
            const initial = yield* client.callTool({ name: 'ephemeral', arguments: {} });
            const [line, value] = Fixtures.lines(initial);
            const handle = yield* Effect.fromOption(Fixtures.issued(line));
            assert.deepStrictEqual([initial.isError === true, value], [false, 'available']);
            MutableRef.set(available, false);
            const refused = yield* client.callTool({ name: 'ephemeral', arguments: { handle } });
            assert.deepStrictEqual([refused.isError, Fixtures.lines(refused), MutableRef.get(invalidCalls)], [true, ['entry no longer available'], 1]);
            const updated = yield* Fixtures.relisted(client, Fixtures.names(client), (names) => !names.includes('ephemeral'));
            assert.include(updated, 'echo');
            const absent = yield* Effect.flip(client.callTool({ name: 'ephemeral', arguments: { handle } }));
            assert.strictEqual(absent.code, -32_602);
        }),
    );

    it.live(
        'lists nothing at once while its endpoint has not answered',
        Effect.fnUntraced(
            function* () {
                const first = yield* Stream.runHead(Upstream.fromHttp({ peer: Fixtures.PEER, key: Fixtures.PEER_LABEL, label: Fixtures.PEER_LABEL, endpoint: Effect.never, refresh: Duration.infinity })).pipe(
                    Effect.timeoutOrElse({ duration: Fixtures.SETTLED, orElse: () => Effect.fail(new Cause.UnknownError(Fixtures.PEER, `upstream source listed nothing after ${Duration.format(Fixtures.SETTLED)}`)) }),
                );
                assert.deepStrictEqual(first, Option.some([]));
            },
            Effect.provide([FetchHttpClient.layer, layerSecureRandom, Layer.succeed(Server.Implementation, Fixtures.MANIFEST)]),
        ),
    );
});
