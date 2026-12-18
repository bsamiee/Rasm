import { assert, describe, it } from '@effect/vitest';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Array, Effect, Layer, Number, Option, Record, Ref, Schema, Struct } from 'effect';
import { McpProtocol, McpSchema, Tool, Toolkit } from 'effect/ai';
import { TestClock } from 'effect/testing';
import { Fixtures } from '#/conformance-server';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CALLS = [
    { name: 'test_error_handling', isError: true, failure: 'This tool intentionally returns an error for testing', blocks: [] },
    {
        name: 'test_multiple_content_types',
        isError: false,
        failure: undefined,
        blocks: [
            { type: 'text', text: 'Multiple content types test:' },
            { type: 'image', mimeType: 'image/png', data: Uint8Array.fromBase64(Fixtures.PNG) },
            { type: 'resource', resource: { uri: 'test://mixed-content-resource', mimeType: 'application/json', text: '{"test":"data","value":123}' } },
        ],
    },
] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Asked = Schema.Struct({ result: Schema.Struct({ resultType: Schema.Literal('input_required'), requestState: Schema.String }) });
const Refused = Schema.Struct({ error: Schema.Struct({ code: Schema.Int }) });
const Listed = Schema.Struct({ result: Schema.Struct({ tools: Schema.Array(Schema.Struct({ name: Schema.String, outputSchema: Schema.optionalKey(Schema.Struct({ properties: Schema.Record(Schema.String, Schema.Unknown) })) })) }) });
const Called = Schema.Struct({ result: McpSchema.CallToolResult });
const Opening = Schema.fromJsonString(Schema.Struct({ handle: Schema.String.check(Schema.isUUID(7)), failure: Schema.optionalKey(Schema.String) }));
const Weather = Schema.Struct({ handle: Schema.String.check(Schema.isUUID(7)), temperature: Schema.Finite, conditions: Schema.String });
const Choice = Toolkit.make(Tool.make('choice', { parameters: Schema.Struct({ item: Schema.Union([Schema.Struct({ name: Schema.String }), Schema.Struct({ label: Schema.String, count: Schema.Int })]) }), success: Schema.String }));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('results', () => {
    it.live(
        'lists output schema declaring handle only for the structured tool',
        Effect.fnUntraced(function* () {
            const { answer } = yield* Fixtures.opened(McpProtocol.v2026_07_28);
            const { result } = yield* Effect.flatMap(answer('tools/list'), Schema.decodeUnknownEffect(Listed));
            assert.deepStrictEqual(
                Array.flatMap(result.tools, ({ name, outputSchema }) => (outputSchema === undefined ? [] : [[name, Record.has(outputSchema.properties, 'handle')]])),
                [['test_structured', true]],
            );
        }),
    );

    it.live.each(CALLS)(
        'answers $name with an issued handle and its failure text in one leading block, the declared outcome and complete payload',
        Effect.fnUntraced(function* ({ name, isError, failure, blocks }) {
            const { tool, probe } = yield* Fixtures.opened(McpProtocol.v2026_07_28);
            const { result } = yield* Effect.flatMap(tool(name), Schema.decodeUnknownEffect(Called));
            const [leading, ...content] = result.content;
            const opening = yield* Schema.decodeUnknownEffect(Opening)(Fixtures.lines({ content: [leading] })[0]);
            assert.deepStrictEqual([result.isError, result.structuredContent, opening.failure, content, yield* Ref.get(probe.calls)], [isError, undefined, failure, blocks, [name]]);
        }),
    );

    it.live(
        'mirrors the structured result including its issued handle in a single leading text block',
        Effect.fnUntraced(function* () {
            const { called, probe } = yield* Fixtures.opened(McpProtocol.v2026_07_28);
            const result = yield* called('test_structured');
            const structured = yield* Schema.decodeUnknownEffect(Weather)(result.structuredContent);
            const mirror = yield* Schema.decodeUnknownEffect(Schema.fromJsonString(Weather))(Fixtures.lines(result)[0]);
            assert.deepStrictEqual(mirror, structured);
            assert.deepStrictEqual([result.isError, result.content.length, Struct.omit(structured, ['handle']), yield* Ref.get(probe.calls)], [false, 1, { temperature: 22.5, conditions: 'Partly cloudy' }, ['test_structured']]);
        }),
    );
});

describe('tool calls through the server', () => {
    it.live(
        'answers a handle it never issued with an error result and never runs the tool',
        Effect.fnUntraced(function* () {
            const { probe, called } = yield* Fixtures.opened(McpProtocol.v2026_07_28);
            const refused = yield* called('test_value', { value: 'kept', handle: 'no-such-handle' });
            assert.deepStrictEqual([refused.isError, Fixtures.lines(refused), yield* Ref.get(probe.calls)], [true, ['handle no-such-handle: not issued here, omit handle for a new one'], []]);
        }),
    );

    it.effect(
        'reuses an issued handle before its idle deadline, refreshes its lifetime, and reissues it empty under the same id after expiry',
        Effect.fnUntraced(function* () {
            const { client, probe } = yield* Fixtures.connected(Layer.empty);
            const started = yield* client.callTool({ name: 'test_value', arguments: { value: 'first' } });
            const handle = yield* Effect.fromOption(Fixtures.issued(Fixtures.lines(started)[0]));
            assert.isFalse(started.isError);
            yield* TestClock.adjust('59 seconds');
            const resumed = yield* client.callTool({ name: 'test_value', arguments: { value: 'second', handle } });
            assert.deepStrictEqual([resumed.isError, Fixtures.lines(resumed)], [false, ['second']]);
            yield* TestClock.adjust('59 seconds');
            const renewed = yield* client.callTool({ name: 'test_value', arguments: { value: 'third', handle } });
            assert.deepStrictEqual([renewed.isError, Fixtures.lines(renewed)], [false, ['third']]);
            yield* TestClock.adjust('61 seconds');
            const expired = yield* client.callTool({ name: 'test_value', arguments: { value: 'expired', handle } });
            const [reissued, value] = Fixtures.lines(expired);
            assert.deepStrictEqual([expired.isError, Fixtures.issued(reissued), value, yield* Ref.get(probe.calls)], [false, Option.some(handle), 'expired', ['test_value', 'test_value', 'test_value', 'test_value']]);
        }),
    );

    it.live(
        'answers a key its strict tool does not take with an error result naming the key, and never runs the tool',
        Effect.fnUntraced(function* () {
            const { probe, called } = yield* Fixtures.opened(McpProtocol.v2026_07_28);
            const started = yield* called('test_simple_text');
            const handle = yield* Effect.fromOption(Fixtures.issued(Fixtures.lines(started)[0]));
            const refused = yield* called('test_value', { handle, value: 'kept', valu: 'kept' });
            assert.deepStrictEqual([refused.isError, Fixtures.lines(refused), yield* Ref.get(probe.calls)], [true, ['Expected no excess property', '  at ["valu"]'], ['test_simple_text']]);
        }),
    );

    it.live(
        'names the invalid value in the union member whose fields match, without invoking the tool',
        Effect.fnUntraced(function* () {
            const calls = yield* Ref.make(0);
            const { client } = yield* Fixtures.connected(Layer.effectDiscard(ToolCall.register(Choice)).pipe(Layer.provide(Choice.toLayer({ choice: () => Ref.update(calls, Number.increment).pipe(Effect.as('chosen')) }))));
            const accepted = yield* client.callTool({ name: 'choice', arguments: { item: { label: 'chosen', count: 7 } } });
            const [leading, body] = Fixtures.lines(accepted);
            const handle = yield* Effect.fromOption(Fixtures.issued(leading));
            assert.deepStrictEqual([accepted.isError, body, yield* Ref.get(calls)], [false, 'chosen', 1]);
            const refused = yield* client.callTool({ name: 'choice', arguments: { handle, item: { label: 'chosen', count: 'many' } } });
            assert.deepStrictEqual([refused.isError, Fixtures.lines(refused), yield* Ref.get(calls)], [true, ['Expected number', '  at ["item"]["count"]'], 1]);
        }),
    );

    it.live(
        'lists no hidden tool, refuses a call to it as an unknown tool, and never runs it',
        Effect.fnUntraced(function* () {
            const { probe, tool, answer } = yield* Fixtures.opened(McpProtocol.v2026_07_28);
            const { result } = yield* Effect.flatMap(answer('tools/list'), Schema.decodeUnknownEffect(Listed));
            const { error } = yield* Effect.flatMap(tool('test_hidden'), Schema.decodeUnknownEffect(Refused));
            assert.deepStrictEqual([Array.map(result.tools, Struct.get('name')).includes('test_hidden'), error.code, yield* Ref.get(probe.calls)], [false, -32_602, []]);
        }),
    );
});

describe('client input of a stateless client', () => {
    it.live(
        'seals the state of an input request so the client cannot read it, opens it on the retry of the same tool, and names on the retry the handle the first call started',
        Effect.fnUntraced(function* () {
            const { tool, called } = yield* Fixtures.opened(McpProtocol.v2026_07_28);
            const asked = yield* Effect.flatMap(tool('test_input'), Schema.decodeUnknownEffect(Asked));
            const answered = yield* Effect.flatMap(tool('test_input', {}, { requestState: asked.result.requestState }), Schema.decodeUnknownEffect(Fixtures.Called));
            const [line, body] = Fixtures.lines(answered.result);
            const resumed = yield* called('test_value', { value: 'kept', handle: yield* Effect.fromOption(Fixtures.issued(line)) });
            assert.deepStrictEqual([asked.result.requestState.split('.').some((part) => new TextDecoder().decode(Uint8Array.fromBase64(part, { alphabet: 'base64url' })).includes(Fixtures.STATE)), answered.result.isError, body, resumed.isError, Fixtures.lines(resumed)], [false, false, Fixtures.STATE, false, ['kept']]);
        }),
    );

    it.live(
        'answers a request state sealed for another tool with an error result naming the refusal, without running the tool',
        Effect.fnUntraced(function* () {
            const { probe, tool } = yield* Fixtures.opened(McpProtocol.v2026_07_28);
            const asked = yield* Effect.flatMap(tool('test_input'), Schema.decodeUnknownEffect(Asked));
            const refused = yield* Effect.flatMap(tool('test_value', { value: 'replayed' }, { requestState: asked.result.requestState }), Schema.decodeUnknownEffect(Fixtures.Called));
            assert.deepStrictEqual([refused.result.isError, Fixtures.lines(refused.result), yield* Ref.get(probe.calls)], [true, ['requestState: not issued for this tool here, call again without it'], ['test_input']]);
        }),
    );
});
