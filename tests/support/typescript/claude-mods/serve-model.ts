import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { Array, Context, Effect, Layer, MutableRef, Predicate, Queue, Schema, Stream } from 'effect';
import { Sse } from 'effect/encoding';
import { HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';

// --- [VALUES] --------------------------------------------------------------------------

const usage = { input_tokens: 3, output_tokens: 7, cache_read_input_tokens: 0, cache_creation_input_tokens: 0 };

// --- [TYPES] ---------------------------------------------------------------------------

type Answer = { readonly thinking?: readonly { readonly thinking: string; readonly signature: string }[]; readonly text?: readonly string[]; readonly toolUses?: readonly { readonly name: string; readonly input: Schema.Json }[] };
type Request = { readonly body: Schema.Json; readonly unanswered: string };

const Text = Schema.Struct({ text: Schema.optionalKey(Schema.String) });
const Block = Text.pipe(Schema.fieldsAssign({ content: Schema.optionalKey(Schema.Union([Schema.String, Schema.Array(Text)])) }));
const Body = Schema.Struct({ model: Schema.String, stream: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))), messages: Schema.Array(Schema.Struct({ role: Schema.String, content: Schema.Union([Schema.String, Schema.Array(Block)]) })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const serveModel = Effect.fnUntraced(function* (answer: (request: Request) => Effect.Effect<Answer> | undefined) {
    const requests = yield* Queue.unbounded<Request>();
    const turns = MutableRef.make(0);
    const reply = Effect.gen(function* () {
        const body = yield* HttpServerRequest.HttpServerRequest.use(({ json }) => Effect.flatMap(json, decodeJson));
        const decoded = yield* decodeBody(body);
        const { messages } = decoded;
        const since = messages.findLastIndex(({ role }) => role === 'assistant') + 1;
        const request = {
            body,
            unanswered: messages
                .slice(since)
                .map(({ content }) => toText(content))
                .join('\n'),
        };
        yield* Queue.offer(requests, request);
        return respond(decoded, MutableRef.getAndIncrement(turns), yield* answer(request) ?? Effect.succeed({ text: ['noted'] }));
    });
    const context = yield* Layer.build(Layer.provideMerge(HttpRouter.serve(HttpRouter.add('POST', '/v1/messages', reply), { disableListenLog: true, disableLogger: true }), Layer.fresh(layerTest)));
    return { env: { ANTHROPIC_BASE_URL: HttpServer.formatAddress(Context.get(context, HttpServer.HttpServer).address) }, requests };
});

const decodeBody = Schema.decodeUnknownEffect(Body);
const decodeJson = Schema.decodeUnknownEffect(Schema.Json);
const encodeJson = Schema.encodeSync(Schema.fromJsonString(Schema.Json));

const toText = (content: string | readonly (typeof Block.Type)[]): string => (Predicate.isString(content) ? content : content.map((block) => block.text ?? toText(block.content ?? '')).join('\n'));

const respond = ({ model, stream }: typeof Body.Type, turn: number, { thinking = [], text = [], toolUses = [] }: Answer) => {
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
    return stream
        ? HttpServerResponse.stream(
              Stream.fromIterable([
                  { type: 'message_start', message: { ...message, content: [], stop_reason: null, stop_sequence: null } },
                  ...blocks.flatMap(({ block, opening, deltas }, index) => [{ type: 'content_block_start', index, content_block: { ...block, ...opening } }, ...deltas.map((delta) => ({ type: 'content_block_delta', index, delta })), { type: 'content_block_stop', index }]),
                  { type: 'message_delta', delta: ending, usage: { output_tokens: usage.output_tokens } },
                  { type: 'message_stop' },
              ]).pipe(
                  Stream.map((event) => Sse.encoder.write({ _tag: 'Event', event: event.type, id: undefined, data: encodeJson(event) })),
                  Stream.encodeText,
              ),
              { contentType: 'text/event-stream' },
          )
        : HttpServerResponse.jsonUnsafe({ ...message, ...ending, content: blocks.map(({ block }) => block) });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { serveModel };
