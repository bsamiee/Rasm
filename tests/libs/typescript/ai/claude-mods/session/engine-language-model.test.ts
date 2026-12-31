import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { expect, layer } from '@effect/vitest';
import { serveModel } from '@rasm/testing-claude-mods/serve-model';
import { Array, Context, Deferred, Effect, Formatter, Function, Layer, Order, Predicate, Queue, Schema, Struct } from 'effect';
import { HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';
import { PluginSession } from '#/plugin-session';

// --- [TYPES] ---------------------------------------------------------------------------

const Sent = Schema.Struct({ tools: Schema.Array(Schema.Struct({ name: Schema.String })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))), system: Schema.Array(Schema.Json), messages: Schema.Array(Schema.Struct({ role: Schema.String, content: Schema.Json })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSent = Schema.decodeUnknownEffect(Sent);

// --- [FIXTURES] ------------------------------------------------------------------------

const MARK = { type: 'ephemeral' };
const PNG = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';
const THOUGHT = { thinking: 'Dark or light?', signature: 'signed' };
const bytes = { _tag: 'Uint8Array', base64: PNG };

const file = (mediaType: string, data: Schema.Json = bytes) => ({ type: 'file', mediaType, data });
const idContaining = (model: string): unknown => expect.stringContaining(model);
const media = (type: 'document' | 'image', mediaType: string) => ({ type, source: { type: 'base64', media_type: mediaType, data: PNG } });
const userMessage = (...content: readonly Schema.Json[]) => [{ role: 'user', content }];

class Studio extends Context.Service<Studio>()('@rasm/test-claude-mods/session/engine-language-model.test/Studio', {
    make: Effect.gen(function* () {
        const [isWaiting, isGone] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
        yield* Layer.build(HttpRouter.serve(HttpRouter.add('GET', '/swatch', HttpServerResponse.uint8Array(Uint8Array.fromBase64(PNG))), { disableListenLog: true, disableLogger: true }));
        const address = yield* HttpServer.addressFormattedWith((formatted) => Effect.succeed(`${formatted}/swatch`));
        const show = (name: string, ...mediaTypes: readonly string[]) => Effect.succeed({ thinking: [THOUGHT], toolUses: [{ name, input: { address, mediaTypes } }] });
        const answers = {
            'Choose a color.': Effect.succeed({ text: ['blue'] }),
            'Choose slowly.': Deferred.succeed(isWaiting, undefined).pipe(
                Effect.andThen(Effect.never),
                Effect.onInterrupt(() => Deferred.succeed(isGone, undefined)),
            ),
            'Show it.': show('swatch', 'image/png', 'application/pdf'),
            'Show your picture.': show('mcp__sample__swatch', 'image/png'),
            'Show your document.': show('mcp__sample__swatch', 'application/pdf'),
        };
        const { env, requests } = yield* serveModel(({ unanswered }) => {
            const matches = Object.entries(answers)
                .map(([words, answer]) => ({ position: unanswered.lastIndexOf(words), answer }))
                .filter(({ position }) => position >= 0);
            return Array.match(matches, { onEmpty: Function.constUndefined, onNonEmpty: (found) => Array.max(found, Order.mapInput(Order.Number, Struct.get('position'))).answer });
        });
        const { evaluate, prompt } = yield* PluginSession.make({ plugin: 'sample-plugin', env, flags: ['--allowedTools', 'mcp__sample__swatch'] });
        const sentRequests = Queue.clear(requests).pipe(Effect.flatMap(Effect.forEach(({ body }) => decodeSent(body))), Effect.map(Array.map(({ messages, system, tools }) => ({ messages, system: system.slice(1), tools: tools.map(({ name }) => name) }))));
        return { address, evaluate, isGone, isWaiting, prompt, sentRequests };
    }),
}) {}

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.effect(Studio, Studio.make).pipe(Layer.provideMerge(Layer.merge(nodeServices, layerTest))), { excludeTestServices: true })('the model of a running session', (it) => {
    it.effect(
        'carries a tool loop to the API and back whole, its thinking, cache marks, pictures and documents with it',
        Effect.fnUntraced(function* () {
            const { evaluate, sentRequests } = yield* Studio;
            const prompt = [
                { role: 'system', content: 'Long rules.', options: { anthropic: { cacheControl: MARK } } },
                ...userMessage(
                    { type: 'text', text: 'Show it.', options: { anthropic: { cacheControl: MARK } } },
                    file('image/png'),
                    { ...file('text/plain', { _tag: 'Uint8Array', base64: btoa('cobalt') }), fileName: 'notes.txt' },
                    { ...file('application/pdf'), options: { anthropic: { documentTitle: 'Colors', documentContext: 'from the archive' } } },
                ),
            ];
            const reply = yield* evaluate('LanguageModel.converse', { model: 'sonnet', thinking: true }, prompt, 'auto', 2);
            const requests = yield* sentRequests;
            const question = {
                role: 'user',
                content: [{ type: 'text', text: 'Show it.', cache_control: MARK }, media('image', 'image/png'), { type: 'document', title: 'notes.txt', source: { type: 'text', media_type: 'text/plain', data: 'cobalt' } }, { ...media('document', 'application/pdf'), title: 'Colors', context: 'from the archive' }],
            };
            const shared = { tools: ['swatch'], system: [{ type: 'text', text: 'Long rules.', cache_control: MARK }] };
            const id: unknown = expect.any(String);

            expect(reply).toMatchObject({
                value: [
                    { type: 'reasoning', text: THOUGHT.thinking, metadata: { anthropic: { info: { type: 'thinking', signature: THOUGHT.signature } } } },
                    { type: 'tool-call', name: 'swatch' },
                    { type: 'response-metadata', modelId: idContaining('sonnet') },
                    { type: 'finish', reason: 'tool-calls' },
                    { type: 'tool-result', name: 'swatch', isFailure: false },
                    { type: 'text', text: 'noted' },
                    { type: 'response-metadata' },
                    { type: 'finish', reason: 'stop' },
                ],
            });
            expect(requests).toMatchObject([
                { ...shared, messages: [question] },
                {
                    ...shared,
                    messages: [
                        question,
                        {
                            role: 'assistant',
                            content: [
                                { type: 'thinking', ...THOUGHT },
                                { type: 'tool_use', id, name: 'swatch' },
                            ],
                        },
                        { role: 'user', content: [{ type: 'tool_result', tool_use_id: id, is_error: false, content: [media('image', 'image/png'), media('document', 'application/pdf')] }] },
                    ],
                },
            ]);
        }),
    );

    it.effect(
        'sends what a file holds where its data is an address or a data URL in words, and a text that mentions an address as it is',
        Effect.fnUntraced(function* () {
            const { address, evaluate, sentRequests } = yield* Studio;
            const text = (data: string) => ({ type: 'document', source: { type: 'text', media_type: 'text/plain', data } });
            const mention = `see ${address} for more`;
            yield* evaluate('LanguageModel.converse', { model: 'haiku' }, userMessage(file('text/plain', 'data:text/plain;base64,Z3LDvG4='), file('image/png', `data:image/png;base64,${PNG}`), file('image/png', address), file('text/plain', mention)), 'none');

            expect(yield* sentRequests).toMatchObject([{ messages: [{ content: [text('grün'), media('image', 'image/png'), media('image', 'image/png'), text(mention)] }] }]);
        }),
    );

    it.effect.each([
        { request: 'no tools', options: {}, prompt: 'Name it.', toolChoice: 'none', tools: [[]], outcome: { value: [{ text: 'noted' }, { modelId: idContaining('haiku') }, { reason: 'stop' }] } },
        { request: 'some of its tools', options: {}, prompt: 'Name it.', toolChoice: { oneOf: ['swatch'] }, tools: [['swatch']], outcome: { value: [{ text: 'noted' }, {}, { reason: 'stop' }] } },
        { request: 'fewer tokens than the answer takes', options: { maxTokens: 7 }, prompt: 'Name it.', toolChoice: 'none', tools: [[]], outcome: { value: [{ text: 'noted' }, {}, { reason: 'length' }] } },
        { request: 'a call of some tool', options: {}, prompt: 'Name it.', toolChoice: 'required', tools: [], outcome: { failure: { _tag: 'InvalidRequestError' } } },
        { request: 'a call of one of some tools', options: {}, prompt: 'Name it.', toolChoice: { oneOf: ['swatch'], mode: 'required' }, tools: [], outcome: { failure: { _tag: 'InvalidRequestError' } } },
        { request: 'citations', options: {}, prompt: userMessage({ ...file('application/pdf'), options: { anthropic: { citations: { enabled: true } } } }), toolChoice: 'none', tools: [], outcome: { failure: { _tag: 'InvalidRequestError' } } },
        { request: 'a title that is no text', options: {}, prompt: userMessage({ ...file('application/pdf'), options: { anthropic: { documentTitle: 7 } } }), toolChoice: 'none', tools: [], outcome: { failure: { _tag: 'InvalidUserInputError' } } },
        { request: 'a sound', options: {}, prompt: userMessage(file('audio/mpeg')), toolChoice: 'none', tools: [], outcome: { failure: { _tag: 'InvalidUserInputError' } } },
    ])(
        'answers a request with $request, or names why no model can',
        Effect.fnUntraced(function* ({ options, prompt, toolChoice, tools, outcome }) {
            const { evaluate, sentRequests } = yield* Studio;
            const reply = yield* evaluate('LanguageModel.converse', { model: 'haiku', ...options }, prompt, toolChoice);
            const requests = yield* sentRequests;

            expect(reply).toMatchObject(outcome);
            expect(requests.map((request) => request.tools)).toStrictEqual(tools);
        }),
    );

    it.effect(
        'continues the conversation of the session with all a request can add to it, and refuses what would be lost',
        Effect.fnUntraced(function* () {
            const { address, evaluate, prompt, sentRequests } = yield* Studio;
            const question = userMessage({ type: 'text', text: 'Is it blue?' }, file('image/png', { _tag: 'URL', href: address }));
            const follow = (options: Schema.Json, toolChoice: string, asking: Schema.Json) => evaluate('LanguageModel.converse', options, asking, toolChoice);
            const early = yield* Effect.all([follow({ from: {} }, 'none', 'Name it.'), evaluate('LanguageModel.text')]);
            yield* prompt('Hello.');
            yield* sentRequests;
            const refusals = yield* Effect.all([follow({ from: {} }, 'auto', 'Name it.'), follow({}, 'auto', 'Name it.'), follow({}, 'none', question), follow({ model: 'haiku' }, 'none', userMessage(file('image/png', { _tag: 'URL', href: `${address}/gone` })))]);
            const requestsOfRefusals = yield* sentRequests;
            const forked = yield* evaluate('LanguageModel.text');
            const continued = yield* follow({ from: {} }, 'none', [{ role: 'system', content: 'Other rules.' }, ...question]);
            const requests = yield* sentRequests;

            expect(early).toMatchObject(Array.replicate({ failure: { _tag: 'InvalidUserInputError' } }, 2));
            expect(refusals).toMatchObject(['InvalidRequestError', 'InvalidRequestError', 'InvalidUserInputError', 'InvalidUserInputError'].map((_tag) => ({ failure: { _tag } })));
            expect(requestsOfRefusals).toStrictEqual([]);
            expect([forked, continued]).toMatchObject([{ value: { text: 'blue' } }, { value: [{ text: 'noted' }, {}, {}] }]);
            expect(requests.map(({ messages }) => messages.at(-1))).toMatchObject([{ content: 'Choose a color.' }, { content: [{ type: 'text', text: 'Is it blue?' }, media('image', 'image/png')] }]);
            expect(requests.map(({ messages }) => messages.some(({ role }) => role === 'assistant'))).toStrictEqual([true, true]);
            expect(requests[1]?.system).toMatchObject([{ text: 'Other rules.' }]);
        }),
    );

    it.effect(
        'gives up a call its caller limits, ends its request, and lets the hook around it go on',
        Effect.fnUntraced(function* () {
            const { evaluate, isGone, isWaiting } = yield* Studio;

            expect(yield* evaluate('LanguageModel.textWithin', '300 millis', { model: 'haiku' }, 'Choose slowly.')).toStrictEqual({ value: { _id: 'Option', _tag: 'None' } });

            yield* Effect.all([Deferred.await(isWaiting), Deferred.await(isGone)]);
        }),
    );

    it.effect(
        "shows the model a picture its mod's tool answers with, and the result in words where that is no picture",
        Effect.fnUntraced(function* () {
            const { prompt, sentRequests } = yield* Studio;
            const resultOf = (words: string) =>
                Effect.andThen(
                    prompt(words),
                    Effect.map(sentRequests, (requests) =>
                        requests
                            .at(-1)
                            ?.messages.flatMap(({ content }) => Array.ensure(content))
                            .findLast(Predicate.hasProperty('tool_use_id')),
                    ),
                );

            expect(yield* resultOf('Show your picture.')).toMatchObject({ type: 'tool_result', content: [media('image', 'image/png')] });
            expect(Formatter.formatJson(yield* resultOf('Show your document.'))).toContain('shown');
        }),
    );
});
