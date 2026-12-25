import { assert, describe, it } from '@effect/vitest';
import { Annotations } from '@rasm/mcp/annotations';
import { Server } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Array, Context, Effect, Layer, Number, Option, Record, Ref, Schema, Struct } from 'effect';
import { McpProtocol, McpSchema, Tool, Toolkit } from 'effect/ai';
import { TestClock } from 'effect/testing';
import { SampleServer } from '#/sample-server';

// --- [TYPES] ---------------------------------------------------------------------------

const Asked = Schema.Struct({ result: Schema.Struct({ resultType: Schema.Literal('input_required'), requestState: Schema.String }) });
const Refused = Schema.Struct({ error: Schema.Struct({ code: Schema.Int }) });
const Listed = Schema.Struct({ result: Schema.Struct({ tools: Schema.Array(Schema.Struct({ name: Schema.String, outputSchema: Schema.optionalKey(Schema.Struct({ properties: Schema.Record(Schema.String, Schema.Unknown) })) })) }) });
const Opening = Schema.fromJsonString(Schema.Struct({ handle: Schema.String.check(Schema.isUUID(7)), failure: Schema.optionalKey(Schema.String) }));
const Weather = Schema.Struct({ handle: Schema.String.check(Schema.isUUID(7)), temperature: Schema.Finite, conditions: Schema.String });
const Choice = Toolkit.make(Tool.make('choice', { parameters: Schema.Struct({ item: Schema.Union([Schema.Struct({ name: Schema.String }), Schema.Struct({ label: Schema.String, count: Schema.Int })]) }), success: Schema.String }));
const Pair = Toolkit.make(Tool.make('described', { description: 'Own words', success: Schema.String }).annotate(Annotations.AlwaysLoad, true), Tool.make('plain', { description: 'Own words', success: Schema.String }));
const Raw = Toolkit.make(Tool.dynamic('raw', { description: 'Takes a JSON Schema known at run time', parameters: { type: 'object', properties: { query: { type: 'string' } }, required: ['query'] }, success: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeCall = Schema.decodeUnknownEffect(Schema.Struct({ result: McpSchema.CallToolResult }));
const decodeWire = Schema.decodeUnknownEffect(Schema.Struct({ result: Schema.Struct({ content: Schema.Array(Schema.Struct({ type: Schema.String, data: Schema.optionalKey(Schema.String) })) }) }));

// --- [FIXTURES] ------------------------------------------------------------------------

const CALLS = [
    { name: 'test_error_handling', isError: true, failure: 'This tool intentionally returns an error for testing', binary: undefined, blocks: [] },
    {
        name: 'test_multiple_content_types',
        isError: false,
        failure: undefined,
        binary: SampleServer.PNG,
        blocks: [
            { type: 'text', text: 'Multiple content types test:' },
            { type: 'image', mimeType: 'image/png', data: Uint8Array.fromBase64(SampleServer.PNG) },
            { type: 'resource', resource: { uri: 'test://mixed-content-resource', mimeType: 'application/json', text: '{"test":"data","value":123}' } },
        ],
    },
] as const;

// --- [TESTS] ---------------------------------------------------------------------------

describe('results', () => {
    it.live(
        'lists output schema declaring handle only for the structured tool',
        Effect.fnUntraced(function* () {
            const { answer } = yield* SampleServer.open(McpProtocol.v2026_07_28);
            const { result } = yield* Effect.flatMap(answer('tools/list'), Schema.decodeUnknownEffect(Listed));
            assert.deepStrictEqual(
                Array.flatMap(result.tools, ({ name, outputSchema }) => (outputSchema === undefined ? [] : [[name, Record.has(outputSchema.properties, 'handle')]])),
                [['test_structured', true]],
            );
        }),
    );

    it.live.each(CALLS)(
        'answers $name with an issued handle and its failure text in one leading block, the declared outcome and complete payload',
        Effect.fnUntraced(function* ({ name, isError, failure, binary, blocks }) {
            const { tool, probe } = yield* SampleServer.open(McpProtocol.v2026_07_28);
            const wire = yield* tool(name);
            const { result } = yield* decodeCall(wire);
            const [leading, ...content] = result.content;
            const opening = yield* Schema.decodeUnknownEffect(Opening)(SampleServer.lines({ content: [leading] })[0]);
            assert.deepStrictEqual([result.isError, result.structuredContent, opening.failure, content, yield* Ref.get(probe.calls)], [isError, undefined, failure, blocks, [name]]);
            assert.strictEqual((yield* decodeWire(wire)).result.content.find(({ type }) => type === 'image')?.data, binary);
        }),
    );

    it.live(
        'mirrors the structured result including its issued handle on first call and omits handle on subsequent calls',
        Effect.fnUntraced(function* () {
            const { callTool, probe } = yield* SampleServer.open(McpProtocol.v2026_07_28);
            const result = yield* callTool('test_structured');
            const structured = yield* Schema.decodeUnknownEffect(Weather)(result.structuredContent);
            const mirror = yield* Schema.decodeUnknownEffect(Schema.fromJsonString(Weather))(SampleServer.lines(result)[0]);
            assert.deepStrictEqual(mirror, structured);
            assert.deepStrictEqual([result.isError, result.content.length, Struct.omit(structured, ['handle'])], [false, 1, { temperature: 22.5, conditions: 'Partly cloudy' }]);
            const next = yield* callTool('test_structured', { handle: structured.handle });
            assert.deepStrictEqual([next.isError, next.structuredContent, SampleServer.lines(next), yield* Ref.get(probe.calls)], [false, { temperature: 22.5, conditions: 'Partly cloudy' }, ['{"temperature":22.5,"conditions":"Partly cloudy"}'], ['test_structured', 'test_structured']]);
        }),
    );
});

describe('tool calls through the server', () => {
    it.live(
        'answers a handle it never issued with an error result and never runs the tool',
        Effect.fnUntraced(function* () {
            const { probe, callTool } = yield* SampleServer.open(McpProtocol.v2026_07_28);
            const refused = yield* callTool('test_value', { value: 'kept', handle: 'no-such-handle' });
            assert.deepStrictEqual([refused.isError, SampleServer.lines(refused), yield* Ref.get(probe.calls)], [true, ['handle no-such-handle: not issued here, omit handle for a new one'], []]);
        }),
    );

    it.effect(
        'reuses an issued handle before its idle deadline, refreshes its lifetime, and reissues it empty under the same id after expiry',
        Effect.fnUntraced(function* () {
            const { client, probe } = yield* SampleServer.connect();
            const started = yield* client.callTool({ name: 'test_value', arguments: { value: 'first' } });
            const handle = yield* Effect.fromOption(SampleServer.readHandle(SampleServer.lines(started)[0]));
            assert.isFalse(started.isError);
            yield* TestClock.adjust('59 seconds');
            const resumed = yield* client.callTool({ name: 'test_value', arguments: { value: 'second', handle } });
            assert.deepStrictEqual([resumed.isError, SampleServer.lines(resumed)], [false, ['second']]);
            yield* TestClock.adjust('59 seconds');
            const renewed = yield* client.callTool({ name: 'test_value', arguments: { value: 'third', handle } });
            assert.deepStrictEqual([renewed.isError, SampleServer.lines(renewed)], [false, ['third']]);
            yield* TestClock.adjust('1 minute');
            const expired = yield* client.callTool({ name: 'test_value', arguments: { value: 'expired', handle } });
            const [reissued, value] = SampleServer.lines(expired);
            assert.deepStrictEqual([expired.isError, SampleServer.readHandle(reissued), value, yield* Ref.get(probe.calls)], [false, Option.some(handle), 'expired', ['test_value', 'test_value', 'test_value', 'test_value']]);
        }),
    );

    it.live(
        'answers a key its strict tool does not take with an error result naming the key, and never runs the tool',
        Effect.fnUntraced(function* () {
            const { probe, callTool } = yield* SampleServer.open(McpProtocol.v2026_07_28);
            const started = yield* callTool('test_simple_text');
            const handle = yield* Effect.fromOption(SampleServer.readHandle(SampleServer.lines(started)[0]));
            const refused = yield* callTool('test_value', { handle, value: 'kept', valu: 'kept' });
            assert.deepStrictEqual([refused.isError, SampleServer.lines(refused), yield* Ref.get(probe.calls)], [true, ['Expected no excess property', '  at ["valu"]'], ['test_simple_text']]);
        }),
    );

    it.live(
        'names the invalid value in the union member whose fields match, without invoking the tool',
        Effect.fnUntraced(function* () {
            const calls = yield* Ref.make(0);
            const { client } = yield* SampleServer.connect(Server.toolkit(Choice).pipe(Layer.provide(Choice.toLayer({ choice: () => Ref.update(calls, Number.increment).pipe(Effect.as('chosen')) }))));
            const accepted = yield* client.callTool({ name: 'choice', arguments: { item: { label: 'chosen', count: 7 } } });
            const [leading, body] = SampleServer.lines(accepted);
            const handle = yield* Effect.fromOption(SampleServer.readHandle(leading));
            assert.deepStrictEqual([accepted.isError, body, yield* Ref.get(calls)], [false, 'chosen', 1]);
            const refused = yield* client.callTool({ name: 'choice', arguments: { handle, item: { label: 'chosen', count: 'many' } } });
            assert.deepStrictEqual([refused.isError, SampleServer.lines(refused), yield* Ref.get(calls)], [true, ['Expected number', '  at ["item"]["count"]'], 1]);
        }),
    );

    it.live(
        'words what a handler refuses inside a parameter as it words a refused parameter',
        Effect.fnUntraced(function* () {
            const Nested = Toolkit.make(Tool.make('plan', { parameters: Schema.Struct({ steps: Schema.String }), success: Schema.String, failure: McpSchema.InvalidParams }));
            const decodeSteps = Schema.decodeEffect(Schema.fromJsonString(Schema.Array(Schema.Union([Schema.Struct({ press: Schema.String }), Schema.Struct({ type: Schema.String, times: Schema.Int })]))));
            const { client } = yield* SampleServer.connect(Server.toolkit(Nested).pipe(Layer.provide(Nested.toLayer({ plan: ({ steps }) => decodeSteps(steps).pipe(Effect.mapBoth({ onFailure: ({ issue }) => ToolCall.invalidParams(issue), onSuccess: ({ length }) => String(length) })) }))));
            const refused = yield* client.callTool({ name: 'plan', arguments: { steps: '[{"press":"a"},{"type":"b","times":"twice"}]' } });
            assert.isTrue(refused.isError);
            assert.include(SampleServer.lines(refused).join('\n'), String.raw`at [1][\"times\"]`);
        }),
    );

    it.live(
        'adds a description to the tool it names, the annotations of a registration to every tool, and marks for loading the tool that asks for it',
        Effect.fnUntraced(function* () {
            const { client } = yield* SampleServer.connect(Server.toolkit(Pair, { descriptions: { described: 'Extra detail' }, annotations: Context.make(Annotations.ResultLimit, 1200) }).pipe(Layer.provide(Pair.toLayer({ described: () => Effect.succeed('ok'), plain: () => Effect.succeed('ok') }))));
            const { tools } = yield* client.listTools();
            assert.deepStrictEqual(
                Array.map(
                    Array.filter(tools, ({ name }) => Object.hasOwn(Pair.tools, name)),
                    ({ name, description, _meta }) => [name, description, _meta],
                ),
                [
                    ['described', 'Own words\nExtra detail', { 'anthropic/maxResultSizeChars': 1200, 'anthropic/alwaysLoad': true }],
                    ['plain', 'Own words', { 'anthropic/maxResultSizeChars': 1200 }],
                ],
            );
        }),
    );

    it.live(
        'lists a tool of a schema known at run time with its own fields beside the handle, and hands it every argument but the handle',
        Effect.fnUntraced(function* () {
            const received = yield* Ref.make<unknown>(undefined);
            const { client } = yield* SampleServer.connect(Server.toolkit(Raw).pipe(Layer.provide(Raw.toLayer({ raw: (query) => Effect.as(Ref.set(received, query), 'answered') }))));
            const { tools } = yield* client.listTools();
            const listed = yield* Effect.fromOption(Array.findFirst(tools, ({ name }) => name === 'raw'));
            assert.deepStrictEqual([Record.keys(listed.inputSchema.properties ?? {}).toSorted(), listed.inputSchema.required], [['handle', 'query'], ['query']]);
            const answered = yield* client.callTool({ name: 'raw', arguments: { query: 'lines', depth: 2 } });
            const [line, text] = SampleServer.lines(answered);
            assert.deepStrictEqual([answered.isError, text, yield* Ref.get(received)], [false, 'answered', { query: 'lines', depth: 2 }]);
            yield* client.callTool({ name: 'raw', arguments: { query: 'kept', handle: yield* Effect.fromOption(SampleServer.readHandle(line)) } });
            assert.deepStrictEqual(yield* Ref.get(received), { query: 'kept' });
        }),
    );

    it.live(
        'lists no hidden tool, refuses a call to it as an unknown tool, and never runs it',
        Effect.fnUntraced(function* () {
            const { probe, tool, answer } = yield* SampleServer.open(McpProtocol.v2026_07_28);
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
            const { tool, callTool } = yield* SampleServer.open(McpProtocol.v2026_07_28);
            const inputRequired = yield* Effect.flatMap(tool('test_input'), Schema.decodeUnknownEffect(Asked));
            const answered = yield* callTool('test_input', {}, { requestState: inputRequired.result.requestState });
            const [line, body] = SampleServer.lines(answered);
            const resumed = yield* callTool('test_value', { value: 'kept', handle: yield* Effect.fromOption(SampleServer.readHandle(line)) });
            assert.deepStrictEqual(
                [inputRequired.result.requestState.split('.').some((part) => new TextDecoder().decode(Uint8Array.fromBase64(part, { alphabet: 'base64url' })).includes(SampleServer.STATE)), answered.isError, body, resumed.isError, SampleServer.lines(resumed)],
                [false, false, SampleServer.STATE, false, ['kept']],
            );
        }),
    );

    it.live(
        'answers a request state sealed for another tool with an error result naming the refusal, without running the tool',
        Effect.fnUntraced(function* () {
            const { probe, tool, callTool } = yield* SampleServer.open(McpProtocol.v2026_07_28);
            const inputRequired = yield* Effect.flatMap(tool('test_input'), Schema.decodeUnknownEffect(Asked));
            const refused = yield* callTool('test_value', { value: 'replayed' }, { requestState: inputRequired.result.requestState });
            assert.deepStrictEqual([refused.isError, SampleServer.lines(refused), yield* Ref.get(probe.calls)], [true, ['requestState: not issued for this tool here, call again without it'], ['test_input']]);
        }),
    );
});
