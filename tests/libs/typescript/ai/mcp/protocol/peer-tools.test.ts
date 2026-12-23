import { assert, describe, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Upstream } from '@rasm/mcp/client/upstream';
import { PeerTools } from '@rasm/mcp/protocol/peer-tools';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Peer } from '@rasm/rpc/transport/peer';
import { Array, Effect, Layer, Option, Queue, Ref, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { McpSchema, Tool, Toolkit } from 'effect/ai';
import { Rpc, RpcGroup, RpcTest } from 'effect/rpc';
import { SampleServer } from '#/sample-server';

// --- [TYPES] ---------------------------------------------------------------------------

class Event extends Schema.Opaque<Event>()(Schema.Struct({ name: Schema.String, target: Schema.OptionFromOptionalKey(Schema.String), detail: Schema.OptionFromOptionalKey(Schema.Json) })) {}
const EventRpcs = RpcGroup.make(Rpc.make('events', { success: Event, error: Schema.ErrorInstance(), stream: true }));
const Plugin = Toolkit.make(Tool.make('unique', { description: 'Plugin-only tool', parameters: Schema.Struct({ destination: Schema.optionalKey(Schema.String) }), success: Schema.String }), Tool.make('ask_peer', { description: 'Requests more input', success: Schema.String, failure: McpSchema.InputRequired }));
const Notice = Schema.fromJsonString(Schema.Struct({ notices: Schema.Array(Schema.Struct({ upstream: Schema.String, event: Schema.String, target: Schema.String, detail: Schema.Json })) }));

// --- [FIXTURES] ------------------------------------------------------------------------

const linked = Effect.fnUntraced(function* ({ silent = [], route = (offered) => Effect.succeed(Array.headNonEmpty(offered)) }: { readonly silent?: readonly Stream.Stream<readonly Upstream<string>[]>[]; readonly route?: Parameters<typeof Upstream.serve<[string], never>>[1]['route'] } = {}) {
    const [calls, events] = yield* Effect.all([Ref.make(Array.empty<string>()), Queue.unbounded<Event>()]);
    const requests = new Set(PeerTools.Rpcs.requests.keys());
    const connect = Effect.fnUntraced(function* (answer: string, identity: string = 'Host') {
        const client = yield* RpcTest.makeClient(PeerTools.Rpcs.merge(EventRpcs)).pipe(
            Effect.provide(
                Layer.merge(
                    PeerTools.toLayer(Plugin).pipe(
                        Layer.provide(
                            Plugin.toLayer({
                                unique: Effect.fnUntraced(function* () {
                                    yield* Ref.update(calls, Array.append(answer));
                                    const { add } = yield* ToolCall;
                                    yield* add(McpSchema.TextContent.make({ text: 'first block' }));
                                    yield* add(McpSchema.TextContent.make({ text: 'second block' }));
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
        const peer: Peer<RpcGroup.Rpcs<typeof PeerTools.Rpcs | typeof EventRpcs>, string> = { key: `ext in ${identity}`, identity, requests, client, serves: (group) => Peer.serves(group)({ requests }), disconnect: () => Effect.void };
        return peer;
    });
    const first = yield* connect('own');
    const peers = yield* SubscriptionRef.make<readonly (typeof first)[]>([first]);
    const proxy = Upstream.serve<Array.NonEmptyReadonlyArray<string>, never>(Array.append(silent, Upstream.fromPeers(SubscriptionRef.changes(peers), { label: Struct.get('key'), events: (peer) => peer.client.events() })), { route }).pipe(Layer.effectDiscard);
    const { client } = yield* SampleServer.connect(proxy);
    yield* SampleServer.relisted(client, SampleServer.names(client), Array.contains('unique'));
    const [line] = SampleServer.lines(yield* client.callTool({ name: 'test_simple_text', arguments: {} }));
    return { client, handle: yield* Effect.fromOption(SampleServer.issued(line)), calls, peers, connect, events };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('linked plugin', () => {
    it.live(
        'answers a key the strict plugin tool does not take with the refusal the plugin words, as an error result',
        Effect.fnUntraced(function* () {
            const { client, handle, calls } = yield* linked();
            const refused = yield* client.callTool({ name: 'unique', arguments: { handle, extra: 'kept' } });
            assert.deepStrictEqual([refused.isError, SampleServer.lines(refused), yield* Ref.get(calls)], [true, ['Expected no excess property', '  at ["extra"]'], []]);
        }, Effect.scoped),
    );

    it.live(
        'runs the plugin tool and forwards its ordered content while another source has listed nothing yet',
        Effect.fnUntraced(function* () {
            const { client, handle, calls } = yield* linked({ silent: [Stream.never] });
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
            const { client, handle } = yield* linked();
            const result = yield* client.callTool({ name: 'ask_peer', arguments: { handle } });
            assert.deepStrictEqual([result.isError, SampleServer.lines(result)], [true, ['ask_peer: client input unsupported over peer RPC']]);
        }),
    );

    it.effect(
        'refuses a tool the peer does not serve, naming the tools it does',
        Effect.fnUntraced(function* () {
            const rpc = yield* RpcTest.makeClient(PeerTools.Rpcs).pipe(Effect.provide(PeerTools.toLayer(Plugin).pipe(Layer.provide(Plugin.toLayer({ unique: () => Effect.succeed('ok'), ask_peer: () => Effect.succeed('ok') })))));
            const unknown = yield* Effect.flip(rpc['tools/call']({ name: 'missing_tool', arguments: {}, context: { clientId: 1, protocolVersion: '2025-11-25', clientCapabilities: {} } }));
            assertInstanceOf(unknown, McpSchema.InvalidParams);
            assert.include(unknown.message, 'unique');
            assert.include(unknown.message, 'ask_peer');
        }),
    );

    it.effect('delivers a peer event with its source and detail in the next handle response', () =>
        SampleServer.supervised(
            Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
                const { client, handle, events } = yield* linked();
                yield* Queue.offer(events, { name: 'sampled', target: Option.some('drawing'), detail: Option.some({ count: 4 }) });
                yield* settle;
                const result = yield* client.callTool({ name: 'test_value', arguments: { handle, value: 'next' } });
                const [line, value] = SampleServer.lines(result);
                assert.deepStrictEqual([yield* Schema.decodeUnknownEffect(Notice)(line), value], [{ notices: [{ upstream: 'ext in Host', event: 'sampled', target: 'drawing', detail: { count: 4 } }] }, 'next']);
            }),
        ),
    );

    it.effect('chooses between peers with the same tool name using the given destination', () =>
        SampleServer.supervised(
            Effect.fnUntraced(function* (settle: Effect.Effect<void>) {
                const options = yield* Ref.make<readonly string[]>([]);
                const { client, handle, peers, connect, calls } = yield* linked({
                    route: (offered, given) =>
                        Ref.set(options, offered).pipe(
                            Effect.andThen(Schema.decodeUnknownEffect(Schema.Literals(['Host', 'Second']))(given['destination'])),
                            Effect.mapError(() => McpSchema.InvalidParams.make({ message: 'unknown destination' })),
                        ),
                });
                const own = yield* SubscriptionRef.get(peers);
                yield* SubscriptionRef.set(peers, [...own, yield* connect('other', 'Second')]);
                yield* settle;
                const selected = yield* client.callTool({ name: 'unique', arguments: { handle, destination: 'Second' } });
                assert.deepStrictEqual([selected.isError, SampleServer.lines(selected), yield* Ref.get(calls), (yield* Ref.get(options)).toSorted()], [false, ['other', 'first block', 'second block'], ['other'], ['Host', 'Second']]);
            }),
        ),
    );

    it.live(
        'withdraws a disconnected peer tool and routes subsequent calls to the reconnected peer',
        Effect.fnUntraced(function* () {
            const { client, handle, calls, peers, connect } = yield* linked();
            const initial = yield* client.callTool({ name: 'unique', arguments: { handle } });
            assert.deepStrictEqual([initial.isError, SampleServer.lines(initial)], [false, ['own', 'first block', 'second block']]);
            yield* SubscriptionRef.set(peers, []);
            yield* SampleServer.relisted(client, SampleServer.names(client), (names) => !names.includes('unique'));
            const absent = yield* Effect.flip(client.callTool({ name: 'unique', arguments: { handle } }));
            assertInstanceOf(absent, McpSchema.McpErrorBase);
            assert.strictEqual(absent.code, -32_602);
            yield* SubscriptionRef.set(peers, [yield* connect('replacement')]);
            yield* SampleServer.relisted(client, SampleServer.names(client), Array.contains('unique'));
            const returned = yield* client.callTool({ name: 'unique', arguments: { handle } });
            assert.deepStrictEqual([returned.isError, SampleServer.lines(returned), yield* Ref.get(calls)], [false, ['replacement', 'first block', 'second block'], ['own', 'replacement']]);
        }, Effect.scoped),
    );
});
