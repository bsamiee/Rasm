import { assert, describe, it } from '@effect/vitest';
import { LinkedTools } from '@rasm/mcp/linked-tools';
import { Upstream } from '@rasm/mcp/upstream';
import { Peer } from '@rasm/rpc/peer';
import { Array, Effect, Layer, Schema, Stream, Struct } from 'effect';
import { Tool, Toolkit } from 'effect/ai';
import { Rpc, RpcGroup, RpcTest } from 'effect/rpc';
import { connected, lines, names, relisted } from '#/fixtures';

// --- [MODELS] --------------------------------------------------------------------------

const Event = Schema.Struct({
    name: Schema.String,
    target: Schema.OptionFromOptionalKey(Schema.String),
    detail: Schema.OptionFromOptionalKey(Schema.Json),
});
const EventRpcs = RpcGroup.make(Rpc.make('events', { success: Event, error: Schema.ErrorInstance(), stream: true }));
const Plugin = Toolkit.make(Tool.make('unique', { description: 'Tool of the plugin alone', success: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const linked = Effect.fnUntraced(function* (silent: readonly Stream.Stream<readonly Upstream<string>[]>[] = []) {
    const client = yield* RpcTest.makeClient(LinkedTools.Rpcs.merge(EventRpcs)).pipe(Effect.provide(Layer.merge(LinkedTools.toLayer(Plugin).pipe(Layer.provide(Plugin.toLayer({ unique: () => Effect.succeed('own') }))), EventRpcs.toLayer({ events: () => Stream.never }))));
    const requests = new Set(LinkedTools.Rpcs.requests.keys());
    const peer: Peer<RpcGroup.Rpcs<typeof LinkedTools.Rpcs | typeof EventRpcs>, string> = {
        key: 'ext in Host',
        identity: 'Host',
        requests,
        client,
        serves: (group) => Peer.serves(group)({ requests }),
        disconnect: () => Effect.void,
    };
    const proxy = Upstream.serve(Array.append(silent, Upstream.fromPeers(Stream.concat(Stream.succeed([peer]), Stream.never), { label: Struct.get('key'), events: ({ client: rpc }) => rpc.events() })), { route: (peers) => Effect.succeed(Array.headNonEmpty(peers)) }).pipe(Layer.effectDiscard);
    const { client: mcp } = yield* connected(proxy);
    const offers = (name: string) => relisted(mcp, names(mcp), Array.contains(name));
    yield* offers('unique');
    const [issued] = lines(yield* mcp.callTool({ name: 'test_simple_text', arguments: {} }));
    const handle = yield* Effect.fromNullishOr(issued?.match(/^handle: (?<id>[^,]+), /u)?.groups?.['id']);
    return { client: mcp, handle, offers };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('linked plugin', () => {
    it.live(
        'answers a key the strict plugin tool does not take with the refusal the plugin words, as an error result',
        Effect.fnUntraced(function* () {
            const { client, handle } = yield* linked();
            const refused = yield* client.callTool({ name: 'unique', arguments: { handle, extra: 'kept' } });
            assert.deepStrictEqual([refused.isError, lines(refused)], [true, ['extra: not a parameter, takes none']]);
        }, Effect.scoped),
    );

    it.live(
        'lists the tools of a plugin while another source has listed nothing yet',
        Effect.fnUntraced(function* () {
            const { offers } = yield* linked([Stream.never]);
            assert.isTrue(Array.contains(yield* offers('unique'), 'unique'));
        }, Effect.scoped),
    );
});
