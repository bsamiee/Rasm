import { describe, expect, it } from '@effect/vitest';
import { makeModel } from '@rasm/claude-harness/host/model';
import type { HookStream, ModelCompleteResult, ModelStreamChunk } from 'claude-code';
import { Chunk, Effect, MutableRef, Option, Schema, Stream } from 'effect';
import { FakeEngine } from '#/fake-engine';

// --- [MODELS] --------------------------------------------------------------------------

const shape = Schema.Struct({ colors: Schema.Array(Schema.Struct({ name: Schema.String.check(Schema.isMinLength(3), Schema.isMaxLength(8)) })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const usage = { input_tokens: 3, output_tokens: 7, cache_read_input_tokens: 0, cache_creation_input_tokens: 0 };
const answer = (text: string, isSchemaApplied = false): ModelCompleteResult => ({ isAnswered: true, text, isSchemaApplied, model: 'sample-model', usage });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Model', () => {
    it.effect.each([
        { text: '{"colors":[{"name":"blue"}]}', applied: true },
        { text: '\n```json\n{"colors":[{"name":"blue"}]}\n```\n', applied: false },
        { text: 'The selected value is:\n```json\n{"colors":[{"name":"blue"}]}\n```\nDone.', applied: false },
        { text: '```json\r\n{"colors":[{"name":"blue"}]}\r\n```\nNotes:\n```text\nDraft\n```', applied: false },
    ])('decodes plain and unapplied fenced JSON: $text', ({ text, applied }) =>
        Effect.gen(function* () {
            const requests = MutableRef.make(Chunk.empty<unknown>());
            const model = makeModel(
                FakeEngine.make({
                    model: {
                        complete: (request) => {
                            MutableRef.update(requests, Chunk.append(request.schema));
                            return Promise.resolve(answer(text, applied));
                        },
                    },
                }),
            );
            const reply = yield* model.completeJson({ model: 'sample-model', prompt: 'Choose a color.', schema: shape });

            expect(reply).toMatchObject({ _tag: 'Answered', value: { colors: [{ name: 'blue' }] }, model: Option.some('sample-model'), isSchemaApplied: Option.some(applied) });
            expect(Chunk.toReadonlyArray(requests.current)).toHaveLength(1);
            expect(Chunk.toReadonlyArray(requests.current)[0]).toMatchObject({ type: 'object', properties: { colors: { type: 'array', items: { type: 'object', properties: { name: { type: 'string' } } } } } });
        }),
    );

    it.effect('asks for a schema without string lengths at any depth, its other bounds kept', () =>
        Effect.gen(function* () {
            const requests = MutableRef.make(Chunk.empty<unknown>());
            const tag = Schema.String.check(Schema.isMinLength(2), Schema.isMaxLength(10), Schema.isPattern(/^[a-z]+$/v));
            const nested = Schema.Struct({ choice: Schema.Union([tag, Schema.Int.check(Schema.isGreaterThanOrEqualTo(1))]), extra: Schema.Record(Schema.String, tag) });
            const model = makeModel(
                FakeEngine.make({
                    model: {
                        complete: (request) => {
                            MutableRef.update(requests, Chunk.append(request.schema));
                            return Promise.resolve(answer('{"choice":"red","extra":{"a":"blue"}}', true));
                        },
                    },
                }),
            );
            yield* model.completeJson({ model: 'sample-model', prompt: 'Nested', schema: nested });
            const serialized = yield* Schema.encodeUnknownEffect(Schema.fromJsonString(Schema.Unknown))(Chunk.toReadonlyArray(requests.current)[0]);

            expect(serialized).not.toContain('"minLength"');
            expect(serialized).not.toContain('"maxLength"');
            expect(serialized).toContain('"pattern"');
            expect(serialized).toContain('"minimum"');
        }),
    );

    it.effect.each([
        { text: '{"colors":[{"name":"a"}]}', applied: false },
        { text: '```json\n{"colors":[{"name":"blue"}]}\n```', applied: true },
    ])('refuses malformed or schema-invalid answers: $text', ({ text, applied }) =>
        Effect.gen(function* () {
            const model = makeModel(FakeEngine.make({ model: { complete: () => Promise.resolve(answer(text, applied)) } }));
            const reply = yield* model.completeJson({ model: 'sample-model', prompt: 'Choose a color.', schema: shape });

            expect(reply).toMatchObject({ _tag: 'InvalidJson', rawText: text });
        }),
    );

    it.effect.each([
        { raw: { isAnswered: false as const, reason: 'api-error' as const, status: 429, error: 'rate_limit' as const, model: 'sample-model', usage }, tag: 'ApiError' as const, status: Option.some(429) },
        { raw: { isAnswered: false as const, reason: 'api-error' as const, status: null, error: 'server_error' as const, model: 'sample-model', usage }, tag: 'ApiError' as const, status: Option.none() },
        { raw: { isAnswered: false as const, reason: 'empty-reply' as const, model: 'sample-model', usage }, tag: 'EmptyReply' as const, status: undefined },
        { raw: { isAnswered: false as const, reason: 'aborted' as const, model: 'sample-model', usage }, tag: 'Aborted' as const, status: undefined },
    ])('tells a completion that ended as $tag, asked for text or JSON', ({ raw, tag, status }) =>
        Effect.gen(function* () {
            const model = makeModel(FakeEngine.make({ model: { complete: () => Promise.resolve(raw) } }));
            const direct = yield* model.complete({ model: 'sample-model', prompt: 'Hi' });
            const parsed = yield* model.completeJson({ model: 'sample-model', prompt: 'Hi', schema: shape });

            expect(direct._tag).toBe(tag);
            expect(parsed._tag).toBe(tag);
            expect(direct._tag === 'ApiError' ? direct.status : undefined).toStrictEqual(status);
        }),
    );

    it.effect('streams text chunks in order followed by Done and disposes the underlying stream', () =>
        Effect.gen(function* () {
            const disposed = MutableRef.make(false);
            const finalResult = answer('blue green');
            const model = makeModel(
                FakeEngine.make({
                    model: {
                        stream: () =>
                            Object.assign(
                                (async function* (): AsyncGenerator<ModelStreamChunk, ModelCompleteResult> {
                                    yield* Stream.toAsyncIterable(Stream.fromArray<ModelStreamChunk>([{ text: 'blue ' }, { text: 'green' }]));
                                    return finalResult;
                                })(),
                                {
                                    result: Promise.resolve(finalResult),
                                    [Symbol.asyncDispose]: () => {
                                        MutableRef.set(disposed, true);
                                        return Promise.resolve();
                                    },
                                },
                            ) satisfies HookStream<ModelStreamChunk, ModelCompleteResult>,
                    },
                }),
            );
            const events = yield* Stream.runCollect(model.stream({ model: 'sample-model', prompt: 'Colors' }));

            expect(events.map((event) => (event._tag === 'Chunk' ? [event._tag, event.text] : [event._tag, event.reply._tag]))).toStrictEqual([
                ['Chunk', 'blue '],
                ['Chunk', 'green'],
                ['Done', 'Answered'],
            ]);
            expect(MutableRef.get(disposed)).toBe(true);
        }),
    );

    it.effect('answers a fork of an empty conversation, text or JSON, as nothing to fork', () =>
        Effect.gen(function* () {
            const model = makeModel(FakeEngine.make({ model: { fork: () => Promise.resolve({ isAnswered: false, reason: 'nothing-to-fork' }) } }));
            const replies = yield* Effect.all([model.fork({ prompt: 'Fork' }), model.forkJson({ prompt: 'Fork', schema: shape })]);

            expect(replies.map(({ _tag }) => _tag)).toStrictEqual(['NothingToFork', 'NothingToFork']);
        }),
    );

    it.effect('decodes the JSON a fork answers', () =>
        Effect.gen(function* () {
            const model = makeModel(FakeEngine.make({ model: { fork: () => Promise.resolve(answer('{"colors":[{"name":"teal"}]}')) } }));

            expect(yield* model.forkJson({ prompt: 'Fork', schema: shape })).toMatchObject({ _tag: 'Answered', value: { colors: [{ name: 'teal' }] } });
        }),
    );

    it.effect.each([
        { raw: 'warm', expected: Option.some('warm') },
        { raw: 'WARM', expected: Option.none() },
    ])('classifies only exact members of the offered labels: $raw', ({ raw, expected }) =>
        Effect.gen(function* () {
            const model = makeModel(FakeEngine.make({ model: { classify: () => Promise.resolve(raw) } }));

            expect(yield* model.classify('orange', ['cool', 'warm'])).toStrictEqual(expected);
        }),
    );
});
