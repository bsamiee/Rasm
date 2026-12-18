import { describe, expect, it } from '@effect/vitest';
import { makeModel } from '@rasm/claude-harness/host/model';
import { Chunk, Effect, MutableRef, Option, Schema } from 'effect';
import { HarnessFixture } from '#/fake-engine';

// --- [TESTS] ---------------------------------------------------------------------------

describe('Model', () => {
    const shape = Schema.Struct({ colors: Schema.Array(Schema.Struct({ name: Schema.String.check(Schema.isMinLength(3), Schema.isMaxLength(8)) })) });

    it.effect.each([
        { text: '{"colors":[{"name":"blue"}]}', applied: true },
        { text: '\n```json\n{"colors":[{"name":"blue"}]}\n```\n', applied: false },
        { text: 'The selected value is:\n```json\n{"colors":[{"name":"blue"}]}\n```\nDone.', applied: false },
        { text: '```json\r\n{"colors":[{"name":"blue"}]}\r\n```\nNotes:\n```text\nDraft\n```', applied: false },
    ])('decodes plain and unapplied fenced JSON: $text', ({ text, applied }) =>
        Effect.gen(function* () {
            const requests = MutableRef.make(Chunk.empty<unknown>());
            const model = makeModel(
                HarnessFixture.host({
                    model: {
                        complete: (request) => {
                            MutableRef.update(requests, Chunk.append(request.schema));
                            return Promise.resolve(HarnessFixture.answer(text, applied));
                        },
                    },
                }),
            );
            const reply = yield* model.completeJson({ model: 'sample-model', prompt: 'Choose a color.', schema: shape });

            expect(reply).toMatchObject({ _tag: 'Answered', value: { colors: [{ name: 'blue' }] }, model: Option.some('sample-model'), isSchemaApplied: Option.some(applied) });
            expect(Chunk.toReadonlyArray(requests.current)).toHaveLength(1);
            expect(Chunk.toReadonlyArray(requests.current)[0]).toMatchObject({ type: 'object', properties: { colors: { type: 'array', items: { type: 'object', properties: { name: { type: 'string' } } } } } });
            expect(Chunk.toReadonlyArray(requests.current)[0]).not.toHaveProperty('properties.colors.items.properties.name.minLength');
            expect(Chunk.toReadonlyArray(requests.current)[0]).not.toHaveProperty('properties.colors.items.properties.name.maxLength');
        }),
    );

    it.effect.each([
        { text: '{"colors":[{"name":"a"}]}', applied: false },
        { text: '```json\n{"colors":[{"name":"blue"}]}\n```', applied: true },
    ])('refuses malformed or schema-invalid answers: $text', ({ text, applied }) =>
        Effect.gen(function* () {
            const model = makeModel(HarnessFixture.host({ model: { complete: () => Promise.resolve(HarnessFixture.answer(text, applied)) } }));
            const reply = yield* model.completeJson({ model: 'sample-model', prompt: 'Choose a color.', schema: shape });

            expect(reply).toMatchObject({ _tag: 'InvalidJson', rawText: text });
        }),
    );

    it.effect.each([
        { raw: 'warm', expected: Option.some('warm') },
        { raw: 'WARM', expected: Option.none() },
    ])('classifies only exact members of the offered labels: $raw', ({ raw, expected }) =>
        Effect.gen(function* () {
            const model = makeModel(HarnessFixture.host({ model: { classify: () => Promise.resolve(raw) } }));

            expect(yield* model.classify('orange', ['cool', 'warm'])).toStrictEqual(expected);
        }),
    );
});
