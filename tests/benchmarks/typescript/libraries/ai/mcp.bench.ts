import { layerAead, layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { layer } from '@effect/platform-node/NodeFileSystem';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server } from '@rasm/mcp/server';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Duration, Effect, Layer, Schema, Struct } from 'effect';
import { McpTest, Tool, Toolkit } from 'effect/ai';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(1, 64);

// --- [MODELS] --------------------------------------------------------------------------

const decodeJson = Schema.decodeSync(Schema.fromJsonString(Schema.Unknown));
const Layout = Schema.Struct({ elements: Schema.Array(Schema.Struct({ id: Schema.String, role: Schema.String, label: Schema.String, frame: Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]) })) });
const Placed = Toolkit.make(Tool.make('place', { description: 'Moves every element frame one point right', parameters: Layout, success: Layout }));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/mcp', () => {
    it('tool call through the in-memory server', ({ bench, random }) =>
        Effect.gen(function* () {
            const draw = random.fork('layout');
            const layout = { elements: Array.makeBy(32, (index) => ({ id: `element-${index}`, role: 'AXButton', label: `Action ${index}`, frame: [draw.float(0, 1200), draw.float(0, 800), draw.float(20, 120), draw.float(20, 40)] as const })) };
            const placed = { elements: layout.elements.map(({ frame: [x, y, width, height], ...element }) => ({ ...element, frame: [x + 1, y, width, height] })) };
            const handlers = Placed.toLayer({ place: ({ elements }) => Effect.succeed({ elements: elements.map(({ frame: [x, y, width, height], ...element }) => ({ ...element, frame: [x + 1, y, width, height] as const })) }) });
            const client = yield* McpTest.makeClient(
                Server.make({ retention: Duration.hours(1), limit: 64, within: Duration.minutes(1), implementation: { name: yield* Server.scheme('bench'), version: '1.0.0' } }).pipe(
                    Effect.flatMap((server) => server.install(Layer.effectDiscard(ToolCall.register(Placed)).pipe(Layer.provide(handlers)))),
                    Layer.effectDiscard,
                    Layer.provide([layerAead, layerSecureRandom, layer]),
                    Layer.orDie,
                ),
                { protocols: Server.protocols },
            );
            const handles = yield* Effect.forEach(
                Array.makeBy(Array.lastNonEmpty(SIZES), () => layout),
                (held) =>
                    client.callTool({ name: 'place', arguments: held }).pipe(
                        Effect.flatMap(({ structuredContent }) => Schema.decodeUnknownEffect(Schema.Struct({ handle: Schema.String }))(structuredContent)),
                        Effect.map(Struct.get('handle')),
                    ),
            );
            const run = Effect.runPromiseWith(yield* Effect.context());
            const rows = Array.map(SIZES, (count) => {
                const calls = Effect.forEach(handles.slice(0, count), (handle) => client.callTool({ name: 'place', arguments: { ...layout, handle } }), { concurrency: 'unbounded' });
                return [
                    BenchmarkCase.async(bench, `server.callTool ${count} concurrent calls`, {
                        work: () => run(calls),
                        validate: (results) => {
                            assert.strictEqual(results.length, count);
                            assert.deepStrictEqual(
                                results.map(({ isError = false, structuredContent, content: [leading] }) => [isError, structuredContent, leading?.type === 'text' ? decodeJson(leading.text) : leading]),
                                Array.makeBy(count, () => [false, placed, placed]),
                            );
                        },
                        fingerprint: (results) => results.map(Struct.get('structuredContent')),
                    }),
                ];
            });
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.runPromise));
});
