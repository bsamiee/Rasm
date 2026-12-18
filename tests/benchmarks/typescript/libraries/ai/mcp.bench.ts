import { layerAead, layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { Workload } from '@rasm/bench/workload';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server } from '@rasm/mcp/server';
import { Array, Duration, Effect, identity, Layer, Number, Schema, Struct } from 'effect';
import { McpTest, Tool, Toolkit } from 'effect/ai';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CALLS = [10, 100] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Layout = Schema.Struct({ elements: Schema.Array(Schema.Struct({ id: Schema.String, role: Schema.String, label: Schema.String, frame: Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]) })) });
const Placement = Toolkit.make(Tool.make('place', { description: 'Moves every element frame one point right', parameters: Layout, success: Layout }));
const decodeLayout = Schema.decodeUnknownSync(Layout);
const decodeJson = Schema.decodeSync(Schema.fromJsonString(Schema.Unknown));

// --- [OPERATIONS] ----------------------------------------------------------------------

const shifted = ({ elements }: typeof Layout.Type): typeof Layout.Type => ({ elements: elements.map(({ frame: [x, y, width, height], ...element }) => ({ ...element, frame: [x + 1, y, width, height] })) });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/mcp', () => {
    it('tool calls through the in-memory server', ({ bench, random }) =>
        Effect.gen(function* () {
            const draw = random.fork('layout');
            const layout: typeof Layout.Type = { elements: Array.makeBy(32, (index) => ({ id: `element-${index}`, role: 'AXButton', label: `Action ${index}`, frame: [draw.float(0, 1200), draw.float(0, 800), draw.float(20, 120), draw.float(20, 40)] })) };
            const placed = shifted(layout);
            const client = yield* McpTest.makeClient(
                Server.make({ retention: Duration.hours(1), limit: Array.max(CALLS, Number.Order), within: Duration.minutes(1), implementation: { name: yield* Server.scheme('bench'), version: '1.0.0' } }).pipe(
                    Effect.flatMap((server) => server.install(Layer.effectDiscard(ToolCall.register(Placement)).pipe(Layer.provide(Placement.toLayer({ place: (parameters) => Effect.succeed(shifted(parameters)) }))))),
                    Layer.effectDiscard,
                    Layer.provide([layerAead, layerSecureRandom, layer]),
                    Layer.orDie,
                ),
                { protocols: Server.protocols },
            );
            const handles = yield* Effect.forEach(Array.replicate(layout, Array.max(CALLS, Number.Order)), (opened) =>
                client.callTool({ name: 'place', arguments: opened }).pipe(
                    Effect.flatMap(({ structuredContent }) => Schema.decodeUnknownEffect(Schema.Struct({ handle: Schema.String }))(structuredContent)),
                    Effect.map(Struct.get('handle')),
                ),
            );
            const run = Effect.runPromiseWith(yield* Effect.context());
            yield* Effect.promise(() =>
                Workload.measure(
                    bench,
                    CALLS.map((count) => [count, handles.slice(0, count)] as const),
                    (workload) => [
                        workload('server.callTool concurrent calls', {
                            work: (held) => run(Effect.forEach(held, (handle) => client.callTool({ name: 'place', arguments: { ...layout, handle } }), { concurrency: 'unbounded' })),
                            verify: (results, held) =>
                                assert.deepStrictEqual(
                                    results.map(({ isError = false, structuredContent, content: [leading] }) => [isError, structuredContent, leading?.type === 'text' ? decodeJson(leading.text) : leading]),
                                    held.map((handle) => [false, { handle, ...placed }, { handle, ...placed }]),
                                ),
                            digest: (results) => results.map(({ structuredContent }) => decodeLayout(structuredContent)),
                            cost: identity,
                        }),
                    ],
                ),
            );
        }).pipe(Effect.scoped, Effect.runPromise));
});
