import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { expect, layer } from '@effect/vitest';
import { Deferred, Effect, FileSystem, Layer, Path, Schema, Stream } from 'effect';
import { Sse } from 'effect/encoding';
import { HttpRouter, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { HeadlessSession } from '#/headless-session';

// --- [TYPES] ---------------------------------------------------------------------------

const Request = Schema.Struct({ model: Schema.String, messages: Schema.Json });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeParts = Schema.decodeUnknownEffect(Schema.Struct({ value: Schema.Array(Schema.String) }));
const encodeText = Schema.encodeSync(Schema.fromJsonString(Schema.Json));
const usage = { input_tokens: 3, output_tokens: 7, cache_read_input_tokens: 0, cache_creation_input_tokens: 0 };
const toEvents = (model: string, words: readonly string[]) =>
    [
        { type: 'message_start', message: { id: 'msg_1', type: 'message', role: 'assistant', model, content: [], stop_reason: null, stop_sequence: null, usage } },
        { type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } },
        ...words.map((text) => ({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text } })),
        { type: 'content_block_stop', index: 0 },
        { type: 'message_delta', delta: { stop_reason: 'end_turn', stop_sequence: null }, usage: { output_tokens: 7 } },
        { type: 'message_stop' },
    ].map((event) => Sse.encoder.write({ _tag: 'Event', event: event.type, id: undefined, data: encodeText(event) }));

const serveModel = Effect.fnUntraced(function* (answer: (messages: string) => Effect.Effect<readonly string[]>) {
    const reply = Effect.gen(function* () {
        const { model, messages } = yield* HttpServerRequest.schemaBodyJson(Request);
        const events = toEvents(model, yield* answer(encodeText(messages)));
        return HttpServerResponse.stream(Stream.fromIterable(events).pipe(Stream.encodeText), { contentType: 'text/event-stream' });
    });
    yield* Layer.build(HttpRouter.serve(HttpRouter.add('POST', '/v1/messages', reply), { disableListenLog: true, disableLogger: true }));
    const address = yield* HttpServer.addressFormattedWith((formatted) => Effect.succeed(formatted));
    return yield* HeadlessSession.make({ plugin: 'sample-plugin', env: { ANTHROPIC_BASE_URL: address } });
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.merge(nodeServices, layerTest), { excludeTestServices: true, buildPerTest: true })('a running session', (it) => {
    it.effect(
        'answers each agent run at once with the completion of its own, whichever ends first',
        Effect.fnUntraced(function* () {
            const isSecondDone = yield* Deferred.make<void>();
            const { evaluate } = yield* serveModel((messages) => (messages.includes('name red') ? Deferred.await(isSecondDone).pipe(Effect.as(['red'])) : Deferred.succeed(isSecondDone, undefined).pipe(Effect.as(['blue']))));

            expect(yield* evaluate('Agents.runAll', 'name red', 'name blue')).toMatchObject({
                value: [
                    { answer: 'red', reason: 'answer' },
                    { answer: 'blue', reason: 'answer' },
                ],
            });
        }),
    );

    it.effect(
        'streams the text of a model in order between its start and its end',
        Effect.fnUntraced(function* () {
            const { evaluate } = yield* serveModel(() => Effect.succeed(['blue ', 'and ', 'green']));
            const { value } = yield* evaluate('LanguageModel.stream', { model: 'haiku' }).pipe(Effect.flatMap(decodeParts));

            expect([value[0], value.slice(1, -2).join(''), ...value.slice(-2)]).toStrictEqual(['text-start', 'blue and green', 'text-end', 'finish']);
        }),
    );

    it.effect(
        'keeps the calls a mod makes itself out of its record',
        Effect.fnUntraced(function* () {
            const [fs, path, host] = yield* Effect.all([FileSystem.FileSystem, Path.Path, HeadlessSession.make({ plugin: 'sample-plugin' })]);
            const file = path.join(host.folder, 'color');
            yield* fs.writeFileString(file, 'cobalt');

            expect(encodeText(yield* host.evaluate('Agents.call', 'Read', { file_path: file }))).toContain('cobalt');
            expect(yield* host.evaluate('ToolCalls.read')).toStrictEqual({ value: {} });
        }),
    );

    it.effect(
        'stays open until the work it detached ends',
        Effect.fnUntraced(function* () {
            const [fs, path, host] = yield* Effect.all([FileSystem.FileSystem, Path.Path, HeadlessSession.make({ plugin: 'sample-plugin' })]);
            const note = path.join(host.folder, 'note');
            yield* host.evaluate('Processes.later', note);
            yield* host.end;
            yield* host.exitStatus;

            expect(yield* fs.readFileString(note)).toBe('done');
        }),
    );
});
