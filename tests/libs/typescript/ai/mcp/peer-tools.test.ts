import { assert, describe, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { PeerTools } from '@rasm/mcp/peer-tools';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Upstream } from '@rasm/mcp/upstream';
import { Peer } from '@rasm/rpc/transport/peer';
import { Array, Effect, Layer, Option, Queue, Ref, Schema, Stream, SubscriptionRef } from 'effect';
import { McpSchema, Tool, Toolkit } from 'effect/ai';
import { Rpc, RpcGroup, RpcTest } from 'effect/rpc';
import { SampleServer } from '#/sample-server';

// --- [TYPES] ---------------------------------------------------------------------------

const EventRpcs = RpcGroup.make(Rpc.make('events', { success: Upstream.Event, error: Schema.ErrorInstance(), stream: true }));
const Plugin = Toolkit.make(Tool.make('unique', { description: 'Plugin-only tool', parameters: Schema.Struct({ destination: Schema.optionalKey(Schema.String) }), success: Schema.String }), Tool.make('ask_peer', { description: 'Requests more input', success: Schema.String, failure: McpSchema.InputRequired }));
const Notice = Schema.fromJsonString(Schema.Struct({ notices: Schema.Array(Schema.Struct({ upstream: Schema.String, event: Schema.String, target: Schema.String, detail: Schema.Json })) }));

// --- [FIXTURES] ------------------------------------------------------------------------

const connectPeer = Effect.fnUntraced(function* ({
    silent = [],
    route,
}: { readonly silent?: readonly Stream.Stream<readonly Upstream<string>[]>[]; readonly route?: (offers: Array.NonEmptyReadonlyArray<Upstream<string>>, given: Readonly<Record<string, unknown>>) => Effect.Effect<Upstream<string>, McpSchema.InvalidParams> } = {}) {
    const [calls, events] = yield* Effect.all([Ref.make(Array.empty<string>()), Queue.unbounded<typeof Upstream.Event.Type>()]);
    const requests = new Set(PeerTools.requests.keys());
    const connect = Effect.fnUntraced(function* (answer: string, identity: string = 'Host') {
        const client = yield* RpcTest.makeClient(PeerTools.merge(EventRpcs)).pipe(
            Effect.provide(
                Layer.merge(
                    PeerTools.toolkit(Plugin).pipe(
                        Layer.provide(
                            Plugin.toLayer({
                                unique: Effect.fnUntraced(function* () {
                                    yield* Ref.update(calls, Array.append(answer));
                                    const { addContent } = yield* ToolCall;
                                    yield* addContent(McpSchema.TextContent.make({ text: 'first block' }));
                                    yield* addContent(McpSchema.TextContent.make({ text: 'second block' }));
                                    return answer;
                                }),
                                ask_peer: () => Effect.fail(McpSchema.InputRequired.make({ requestState: 'draft' })),
                            }),
                        ),
                    ),
                    EventRpcs.toLayer({ events: () => Stream.fromQueue(events) }),
                ),
            ),
        );
        return new Peer<RpcGroup.Rpcs<typeof PeerTools | typeof EventRpcs>, string>({ key: `ext in ${identity}`, identity, requests, client, disconnect: () => Effect.void });
    });
    const first = yield* connect('own');
    const peers = yield* SubscriptionRef.make<readonly (typeof first)[]>([first]);
    const proxy = Upstream.layer([Upstream.peers(SubscriptionRef.changes(peers), { events: (peer) => peer.client.events() }), ...silent], { route });
    const { client } = yield* SampleServer.connect(proxy);
    yield* SampleServer.awaitListing(client, SampleServer.names(client), Array.contains('unique'));
    const [line] = SampleServer.lines(yield* client.callTool({ name: 'test_simple_text', arguments: {} }));
    return { client, handle: yield* Effect.fromOption(SampleServer.readHandle(line)), calls, peers, connect, events };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('linked plugin', () => {
    it.live(
        'answers a key the strict plugin tool does not take with the refusal the plugin words, as an error result',
        Effect.fnUntraced(function* () {
            const { client, handle, calls } = yield* connectPeer();
            const refused = yield* client.callTool({ name: 'unique', arguments: { handle, extra: 'kept' } });
            assert.deepStrictEqual([refused.isError, SampleServer.lines(refused), yield* Ref.get(calls)], [true, ['Expected no excess property', '  at ["extra"]'], []]);
        }, Effect.scoped),
    );

    it.live(
        'runs the plugin tool and forwards its ordered content while another source has listed nothing yet',
        Effect.fnUntraced(function* () {
            const { client, handle, calls } = yield* connectPeer({ silent: [Stream.never] });
            const result = yield* client.callTool({ name: 'unique', arguments: { handle } });
            assert.deepStrictEqual(
                [result.isError, result.content, yield* Ref.get(calls)],
                [
                    false,
                    [
                        { type: 'text', text: 'own' },
                        { type: 'text', text: 'first block' },
                        { type: 'text', text: 'second block' },
                    ],
                    ['own'],
                ],
            );
        }, Effect.scoped),
    );

    it.live(
        'refuses a request for further input across a peer-only call',
        Effect.fnUntraced(function* () {
            const { client, handle } = yield* connectPeer();
            const result = yield* client.callTool({ name: 'ask_peer', arguments: { handle } });
            assert.deepStrictEqual([result.isError, SampleServer.lines(result)], [true, ['ask_peer: client input unsupported over peer RPC']]);
        }),
    );

    it.effect(
        'refuses a tool the peer does not serve, naming the tools it does',
        Effect.fnUntraced(function* () {
            const rpc = yield* RpcTest.makeClient(PeerTools).pipe(Effect.provide(PeerTools.toolkit(Plugin).pipe(Layer.provide(Plugin.toLayer({ unique: () => Effect.succeed('ok'), ask_peer: () => Effect.succeed('ok') })))));
            const unknown = yield* Effect.flip(rpc['tools/call']({ name: 'missing_tool', arguments: {}, context: { clientId: 1, protocolVersion: '2025-11-25', clientCapabilities: {} } }));
            assertInstanceOf(unknown, McpSchema.InvalidParams);
            assert.include(unknown.message, 'unique');
            assert.include(unknown.message, 'ask_peer');
        }),
    );

    it.effect('delivers a peer event with its source and detail in the next handle response', () =>
        SampleServer.withSupervisor(
            Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
                const { client, handle, events } = yield* connectPeer();
                yield* Queue.offer(events, { name: 'sampled', target: Option.some('drawing'), detail: Option.some({ count: 4 }) });
                yield* settle;
                const result = yield* client.callTool({ name: 'test_value', arguments: { handle, value: 'next' } });
                const [line, value] = SampleServer.lines(result);
                assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Notice)(line), value], [{ notices: [{ upstream: 'ext in Host', event: 'sampled', target: 'drawing', detail: { count: 4 } }] }, 'next']);
            }),
        ),
    );

    it.effect('chooses between peers with the same tool name using the given destination', () =>
        SampleServer.withSupervisor(
            Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
                const options = yield* Ref.make<readonly string[]>([]);
                const { client, handle, peers, connect, calls } = yield* connectPeer({
                    route: (offers, given) =>
                        Ref.set(
                            options,
                            offers.map(({ peer }) => peer),
                        ).pipe(
                            Effect.andThen(
                                Effect.fromOption(
                                    Array.findFirst(offers, ({ peer }) => peer === given['destination']),
                                    () => McpSchema.InvalidParams.make({ message: `unique: no peer named so, serving in ${offers.map(({ peer }) => peer).join(', ')}` }),
                                ),
                            ),
                        ),
                });
                const own = yield* SubscriptionRef.get(peers);
                yield* SubscriptionRef.set(peers, [...own, yield* connect('other', 'Second')]);
                yield* settle;
                const refused = yield* client.callTool({ name: 'unique', arguments: { handle, destination: 'Ghost' } });
                assert.deepStrictEqual([refused.isError, SampleServer.lines(refused), yield* Ref.get(calls)], [true, ['unique: no peer named so, serving in Host, Second'], []]);
                const selected = yield* client.callTool({ name: 'unique', arguments: { handle, destination: 'Second' } });
                assert.deepStrictEqual([selected.isError, SampleServer.lines(selected), yield* Ref.get(calls), (yield* Ref.get(options)).toSorted()], [false, ['other', 'first block', 'second block'], ['other'], ['Host', 'Second']]);
            }),
        ),
    );

    it.live(
        'withdraws a disconnected peer tool and routes subsequent calls to the reconnected peer',
        Effect.fnUntraced(function* () {
            const { client, handle, calls, peers, connect } = yield* connectPeer();
            const initial = yield* client.callTool({ name: 'unique', arguments: { handle } });
            assert.deepStrictEqual([initial.isError, SampleServer.lines(initial)], [false, ['own', 'first block', 'second block']]);
            yield* SubscriptionRef.set(peers, []);
            yield* SampleServer.awaitListing(client, SampleServer.names(client), (names) => !names.includes('unique'));
            const absent = yield* Effect.flip(client.callTool({ name: 'unique', arguments: { handle } }));
            assertInstanceOf(absent, McpSchema.McpErrorBase);
            assert.strictEqual(absent.code, -32_602);
            yield* SubscriptionRef.set(peers, [yield* connect('replacement')]);
            yield* SampleServer.awaitListing(client, SampleServer.names(client), Array.contains('unique'));
            const returned = yield* client.callTool({ name: 'unique', arguments: { handle } });
            assert.deepStrictEqual([returned.isError, SampleServer.lines(returned), yield* Ref.get(calls)], [false, ['replacement', 'first block', 'second block'], ['own', 'replacement']]);
        }, Effect.scoped),
    );
});
