import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { Array, Effect, Layer, Predicate, Queue, Schema, Stream } from 'effect';
import { Sse } from 'effect/encoding';
import { HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [TYPES] ---------------------------------------------------------------------------

const Block = Schema.Struct({ text: Schema.String.pipe(Schema.optionalKey), content: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Schema.Struct({ text: Schema.String.pipe(Schema.optionalKey) }))])) });
const Body = Schema.fromJsonString(
    Schema.StructWithRest(Schema.Struct({ model: Schema.String, stream: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))), messages: Schema.Array(Schema.Struct({ role: Schema.String, content: Schema.Union([Schema.String, Schema.Array(Block)]) })) }), [Schema.Record(Schema.String, Schema.Json)]),
);

type Request = { readonly body: Schema.Json; readonly unanswered: string };
type Answer = { readonly thinking?: readonly { readonly thinking: string; readonly signature: string }[]; readonly text?: readonly string[]; readonly toolUses?: readonly { readonly name: string; readonly input: Schema.Json }[] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeBody = Schema.decodeEffect(Body);
const decodeJson = Schema.decodeEffect(Schema.fromJsonString(Schema.Json));
const encodeJson = Schema.encodeSync(Schema.fromJsonString(Schema.Json));

const toText = (content: (typeof Body.Type)['messages'][number]['content']): string => (Predicate.isString(content) ? content : content.map(({ text, content: result = [] }) => text ?? (Predicate.isString(result) ? result : result.map((block) => block.text ?? '').join('\n'))).join('\n'));

const usage = { input_tokens: 3, output_tokens: 7, cache_read_input_tokens: 0, cache_creation_input_tokens: 0 };

const toMessage = (model: string, turn: number, { thinking = [], text = [], toolUses = [] }: Answer) => {
    const blocks = [
        ...thinking.map((block) => ({
            block: { type: 'thinking', ...block },
            opening: { thinking: '', signature: '' },
            deltas: [
                { type: 'thinking_delta', thinking: block.thinking },
                { type: 'signature_delta', signature: block.signature },
            ],
        })),
        ...(Array.isReadonlyArrayEmpty(text) ? [] : [{ block: { type: 'text', text: text.join('') }, opening: { text: '' }, deltas: text.map((words) => ({ type: 'text_delta', text: words })) }]),
        ...toolUses.map(({ name, input }, index) => ({ block: { type: 'tool_use', id: `toolu_${turn}_${index}`, name, input }, opening: { input: {} }, deltas: [{ type: 'input_json_delta', partial_json: encodeJson(input) }] })),
    ];
    const ending = { stop_reason: Array.isReadonlyArrayEmpty(toolUses) ? 'end_turn' : 'tool_use', stop_sequence: null };
    const message = { id: `msg_${turn}`, type: 'message', role: 'assistant', model, usage };
    const events = [
        { type: 'message_start', message: { ...message, content: [], stop_reason: null, stop_sequence: null } },
        ...blocks.flatMap(({ block, opening, deltas }, index) => [{ type: 'content_block_start', index, content_block: { ...block, ...opening } }, ...deltas.map((delta) => ({ type: 'content_block_delta', index, delta })), { type: 'content_block_stop', index }]),
        { type: 'message_delta', delta: ending, usage: { output_tokens: usage.output_tokens } },
        { type: 'message_stop' },
    ];
    return { whole: { ...message, ...ending, content: blocks.map(({ block }) => block) }, events: events.map((event) => Sse.encoder.write({ _tag: 'Event', event: event.type, id: undefined, data: encodeJson(event) })) };
};

const serveModel = Effect.fnUntraced(function* (answer: (request: Request) => Effect.Effect<Answer>) {
    const requests = yield* Queue.unbounded<Request>();
    const turns = Iterator.from({ next: () => ({ done: false, value: undefined }) }).map((_, index) => index);
    const reply = Effect.gen(function* () {
        const source = yield* Effect.flatMap(HttpServerRequest.HttpServerRequest, ({ text }) => text);
        const [body, { model, messages, stream }] = yield* Effect.all([decodeJson(source), decodeBody(source)]);
        const since = messages.findLastIndex(({ role }) => role === 'assistant') + 1;
        const request = {
            body,
            unanswered: messages
                .slice(since)
                .map(({ content }) => toText(content))
                .join('\n'),
        };
        yield* Queue.offer(requests, request);
        const { whole, events } = toMessage(model, turns.next().value ?? 0, yield* answer(request));
        return stream ? HttpServerResponse.stream(Stream.fromIterable(events).pipe(Stream.encodeText), { contentType: 'text/event-stream' }) : HttpServerResponse.jsonUnsafe(whole);
    });
    const context = yield* Layer.build(Layer.provideMerge(HttpRouter.serve(HttpRouter.add('POST', '/v1/messages', reply), { disableListenLog: true, disableLogger: true }), Layer.fresh(layerTest)));
    const url = yield* HttpServer.addressFormattedWith((formatted) => Effect.succeed(formatted)).pipe(Effect.provideContext(context));
    return { url, requests };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { serveModel };
