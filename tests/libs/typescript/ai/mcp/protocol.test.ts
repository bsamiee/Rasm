import { assert, describe, it } from '@effect/vitest';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server } from '@rasm/mcp/server';
import { Array, Deferred, Duration, Effect, Fiber, Layer, Option, Queue, Schema, Struct } from 'effect';
import { McpProtocol, Tool, Toolkit } from 'effect/ai';
import { TestClock } from 'effect/testing';
import { Fixtures } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROTOCOL = McpProtocol.v2025_11_25;
const INITIALIZE = { jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: PROTOCOL.protocolVersion, capabilities: {}, clientInfo: { name: 'gate', version: '1.0.0' } } } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Instructed = Schema.Struct({ result: Schema.Struct({ instructions: Schema.String }) });
const Problem = Schema.Struct({ type: Schema.Literal('about:blank'), status: Schema.Literal(403), title: Schema.Literal('Forbidden') });
const OriginRefused = Schema.Struct({ jsonrpc: Schema.Literal('2.0'), id: Schema.Null, error: Schema.Struct({ code: Schema.Literal(-32_600), message: Schema.String }) });
const ProgressTool = Toolkit.make(Tool.make('calculation', { success: Schema.String }));
const Answered = Schema.Struct({ id: Schema.String, result: Schema.Struct({ content: Schema.NonEmptyArray(Schema.Unknown) }) });
const Progress = Schema.Struct({ method: Schema.Literal('notifications/progress'), params: Schema.Struct({ progressToken: Schema.Union([Schema.String, Schema.Finite]), progress: Schema.Finite, total: Schema.optionalKey(Schema.Finite) }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('DNS-rebinding gate of an endpoint bound to 192.0.2.10:7000 allowing mcp.example', () => {
    it.live.each([
        { host: 'attacker.example', status: 403 },
        { host: 'attacker.example:7000', status: 403 },
        { host: 'localhost', status: 200 },
        { host: '127.0.0.1:9', status: 200 },
        { host: '[::1]:7000', status: 200 },
        { host: 'mcp.example:8080', status: 200 },
        { host: '192.0.2.10:7000', status: 200 },
    ] as const)(
        'answers a request addressed to Host $host with $status',
        Effect.fnUntraced(function* ({ host, status }) {
            const { post, messages } = yield* Fixtures.opened(PROTOCOL, { handshake: false });
            const response = yield* post(INITIALIZE, { headers: { host } });
            assert.strictEqual(response.status, status);
            yield* status === 403
                ? Effect.gen(function* () {
                      assert.include(response.headers.get('content-type') ?? '', 'application/problem+json');
                      assert.deepStrictEqual(yield* Schema.decodeUnknownEffect(Problem)(yield* Effect.promise(() => response.json())), { type: 'about:blank', status: 403, title: 'Forbidden' });
                  })
                : Effect.flatMap(messages(response), ([message]) => Schema.decodeUnknownEffect(Instructed)(message));
        }),
    );

    it.live.each([
        { origin: 'https://attacker.example', status: 403 },
        { origin: 'http://localhost:7001', status: 403 },
        { origin: 'http://localhost:7000', status: 200 },
        { origin: 'http://[::1]:7000', status: 200 },
        { origin: 'https://mcp.example', status: 200 },
        { origin: 'http://192.0.2.10:7000', status: 200 },
    ] as const)(
        'answers a request from Origin $origin with $status',
        Effect.fnUntraced(function* ({ origin, status }) {
            const { post, messages } = yield* Fixtures.opened(PROTOCOL, { handshake: false });
            const response = yield* post(INITIALIZE, { headers: { origin } });
            assert.strictEqual(response.status, status);
            yield* status === 403
                ? Effect.gen(function* () {
                      assert.include(response.headers.get('content-type') ?? '', 'application/json');
                      const denied = yield* Schema.decodeUnknownEffect(OriginRefused)(yield* Effect.promise(() => response.json()));
                      assert.strictEqual(denied.error.message, `Origin '${origin}' is not allowed`);
                  })
                : Effect.flatMap(messages(response), ([message]) => Schema.decodeUnknownEffect(Instructed)(message));
        }),
    );
});

describe('session of a stateful client', () => {
    it.live(
        'states the instructions of the server and of each visible registration at initialize, never those of a hidden one',
        Effect.fnUntraced(function* () {
            const { initialize, messages } = yield* Fixtures.opened(PROTOCOL, { handshake: false });
            const [message] = yield* Effect.flatMap(initialize, messages);
            const lines = (yield* Schema.decodeUnknownEffect(Instructed)(message)).result.instructions.split('\n');
            assert.deepStrictEqual(lines, [Fixtures.INSTRUCTIONS.stated, Fixtures.INSTRUCTIONS.shown]);
        }),
    );

    it.live(
        'reports each progress step under the token of its request before the result, and none to a request without a token',
        Effect.fnUntraced(function* () {
            const { call } = yield* Fixtures.opened(PROTOCOL);
            const tokened = yield* call('tools/call', { name: 'test_tool_with_progress', arguments: {}, _meta: { progressToken: 'progress-1' } }, 'tokened');
            const plain = yield* call('tools/call', { name: 'test_tool_with_progress', arguments: {} }, 'plain');
            assert.deepStrictEqual(
                {
                    before: Array.map(tokened.slice(0, -1), (message) => Schema.decodeUnknownOption(Progress)(message)),
                    answered: Array.map([tokened.at(-1), ...plain], (message) => Option.map(Schema.decodeUnknownOption(Answered)(message), Struct.get('id'))),
                },
                { before: [0, 50, 100].map((progress) => Option.some({ method: 'notifications/progress', params: { progressToken: 'progress-1', progress, total: 100 } })), answered: [Option.some('tokened'), Option.some('plain')] },
            );
        }),
    );
});

describe('keep-alive progress', () => {
    it.effect(
        'advances idle progress after one minute and offsets the next report under a numeric token',
        Effect.fnUntraced(function* () {
            const [started, resume] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
            const registrations = Server.toolkit(ProgressTool).pipe(
                Layer.provide(
                    ProgressTool.toLayer({
                        calculation: () => ToolCall.use(({ progress }) => progress({ progress: 3, total: 10 }).pipe(Effect.andThen(Deferred.succeed(started, undefined)), Effect.andThen(Deferred.await(resume)), Effect.andThen(progress({ progress: 5, total: 10 })), Effect.as('complete'))),
                    }),
                ),
            );
            const { client } = yield* Fixtures.connected(registrations, { within: Duration.minutes(5) });
            const pending = yield* Effect.forkChild(client.callTool({ name: 'calculation', arguments: {}, _meta: { progressToken: 81 } }));
            yield* Deferred.await(started);
            const first = yield* Queue.take(client.notifications);
            assert.deepStrictEqual(first, { _tag: 'Notification', method: 'notifications/progress', payload: { progressToken: 81, progress: 3, total: 10 } });
            yield* TestClock.adjust('59 seconds');
            assert.strictEqual(yield* Queue.size(client.notifications), 0);
            yield* TestClock.adjust('1 second');
            const tick = yield* Queue.take(client.notifications);
            assert.deepStrictEqual(tick, { _tag: 'Notification', method: 'notifications/progress', payload: { progressToken: 81, progress: 4 } });
            yield* Deferred.succeed(resume, undefined);
            const final = yield* Queue.take(client.notifications);
            assert.deepStrictEqual(final, { _tag: 'Notification', method: 'notifications/progress', payload: { progressToken: 81, progress: 6, total: 11 } });
            assert.deepStrictEqual(Fixtures.lines(yield* Fiber.join(pending)).slice(1), ['complete']);
        }),
    );
});
