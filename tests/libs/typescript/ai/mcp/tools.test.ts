import { assert, describe, it } from '@effect/vitest';
import { Array, Effect, Option, Record, Ref, Schema, Struct, UndefinedOr } from 'effect';
import { McpProtocol } from 'effect/ai';
import { Fixtures } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROTOCOL = McpProtocol.v2026_07_28;
const CALLS = {
    test_simple_text: { given: {}, types: ['text', 'text'] },
    test_value: { given: { value: 'kept' }, types: ['text', 'text'] },
    test_image_content: { given: {}, types: ['text', 'image'] },
    test_embedded_resource: { given: {}, types: ['text', 'resource'] },
    test_structured: { given: {}, types: ['text'], structured: { temperature: 22.5, conditions: 'Partly cloudy' } },
    test_error_handling: { given: {}, types: ['text', 'text'] },
    test_multiple_content_types: { given: {}, types: ['text', 'text', 'image', 'resource'] },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Asked = Schema.Struct({ result: Schema.Struct({ resultType: Schema.Literal('input_required'), requestState: Schema.String }) });
const Refused = Schema.Struct({ error: Schema.Struct({ code: Schema.Int }) });
const Listed = Schema.Struct({ result: Schema.Struct({ tools: Schema.Array(Schema.Struct({ name: Schema.String, outputSchema: Schema.optionalKey(Schema.Struct({ properties: Schema.Record(Schema.String, Schema.Unknown) })) })) }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe.each([McpProtocol.v2025_11_25, McpProtocol.v2026_07_28])('results speaking $protocolVersion', (protocol) => {
    it.live(
        'lists an output schema declaring the handle for the structured tool alone, and answers every call with the handle leading its structured content or its blocks',
        Effect.fnUntraced(function* () {
            const { called, answer } = yield* Fixtures.opened(protocol);
            const { result } = yield* Effect.flatMap(answer('tools/list'), Schema.decodeUnknownEffect(Listed));
            const results = yield* Effect.all(Record.map(CALLS, ({ given }, name) => called(name, given)));
            assert.deepStrictEqual(
                [
                    Array.flatMap(result.tools, ({ name, outputSchema }) => (outputSchema === undefined ? [] : [[name, Record.has(outputSchema.properties, 'handle')]])),
                    Record.map(results, ({ content, structuredContent }) => ({ handled: Option.isSome(Fixtures.issued(Fixtures.lines({ content })[0])), structured: UndefinedOr.map(structuredContent, Record.remove('handle')), types: Array.map(content, Struct.get('type')) })),
                ],
                [[['test_structured', true]], Record.map(CALLS, ({ types, ...row }) => ({ handled: true, structured: 'structured' in row ? row.structured : undefined, types }))],
            );
        }),
    );
});

describe('tool calls through the server', () => {
    it.live(
        'answers a handle it never issued with an error result and never runs the tool, which runs under a handle it issued',
        Effect.fnUntraced(function* () {
            const { probe, called } = yield* Fixtures.opened(PROTOCOL);
            const issued = yield* called('test_value', { value: 'kept' });
            const refused = yield* called('test_value', { value: 'kept', handle: 'no-such-handle' });
            assert.deepStrictEqual([issued.isError, refused.isError, yield* Ref.get(probe.calls)], [false, true, ['test_value']]);
        }),
    );

    it.live(
        'answers a key its strict tool does not take with an error result naming the key, and never runs the tool',
        Effect.fnUntraced(function* () {
            const { probe, called } = yield* Fixtures.opened(PROTOCOL);
            const refused = yield* called('test_value', { value: 'kept', valu: 'kept' });
            assert.deepStrictEqual([refused.isError, Array.drop(Fixtures.lines(refused), 1), yield* Ref.get(probe.calls)], [true, ['Expected no excess property', '  at ["valu"]'], []]);
        }),
    );

    it.live(
        'lists no hidden tool, refuses a call to it as an unknown tool, and never runs it',
        Effect.fnUntraced(function* () {
            const { probe, tool, answer } = yield* Fixtures.opened(PROTOCOL);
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
            const { tool, called } = yield* Fixtures.opened(PROTOCOL);
            const asked = yield* Effect.flatMap(tool('test_input'), Schema.decodeUnknownEffect(Asked));
            const answered = yield* Effect.flatMap(tool('test_input', {}, { requestState: asked.result.requestState }), Schema.decodeUnknownEffect(Fixtures.Called));
            const [line, body] = Fixtures.lines(answered.result);
            const resumed = yield* called('test_value', { value: 'kept', handle: yield* Effect.fromOption(Fixtures.issued(line)) });
            assert.deepStrictEqual([asked.result.requestState.split('.').some((part) => new TextDecoder().decode(Uint8Array.fromBase64(part, { alphabet: 'base64url' })).includes(Fixtures.STATE)), answered.result.isError, body, resumed.isError, Fixtures.lines(resumed)], [false, false, Fixtures.STATE, false, ['kept']]);
        }),
    );

    it.live.each([
        { label: 'altered in one sealed byte', tool: 'test_input', altered: (state: string) => state.replace(/(?<=\.)[^.](?=[^.]*$)/u, (sealed) => (sealed === 'A' ? 'B' : 'A')) },
        { label: 'sealed for another tool', tool: 'test_value', altered: (state: string) => state },
    ] as const)(
        'answers a request state $label with an error result naming the refusal, without running the tool',
        Effect.fnUntraced(function* ({ tool: target, altered }) {
            const { probe, tool } = yield* Fixtures.opened(PROTOCOL);
            const asked = yield* Effect.flatMap(tool('test_input'), Schema.decodeUnknownEffect(Asked));
            const refused = yield* Effect.flatMap(tool(target, { value: 'replayed' }, { requestState: altered(asked.result.requestState) }), Schema.decodeUnknownEffect(Fixtures.Called));
            assert.deepStrictEqual([refused.result.isError, Fixtures.lines(refused.result), yield* Ref.get(probe.calls)], [true, ['requestState: not issued for this tool here, call again without it'], ['test_input']]);
        }),
    );
});
