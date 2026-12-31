import type { ModelCompleteResult, ModelForkResult } from 'claude-code';
import { expect } from 'claude-code/testing';
import { Formatter } from 'effect';
import { it } from '#/sample-plugin/tests/it';
import { operate } from '#/sample-plugin/tests/operate';
import { Recorder } from '#/sample-plugin/tests/recorder';

// --- [FIXTURES] ------------------------------------------------------------------------

const COLORS = { value: { count: 3, names: ['blue', 'green'], shares: { blue: 0.25 } } };
const FENCE = '```';
const INVALID = { failure: { _tag: 'StructuredOutputError' } };
const MODEL = { model: 'sample' };
const REPLY = '{"count":3,"names":["blue","green"],"shares":[{"0":"blue","1":0.25}]}';
const usage = { input_tokens: 3, output_tokens: 7, cache_read_input_tokens: 0, cache_creation_input_tokens: 0 };

const completion = (text: string, isSchemaApplied = false): ModelCompleteResult => ({ isAnswered: true, text, isSchemaApplied, model: 'sample', usage });

const ANSWERS: readonly { readonly answer: string; readonly result: ModelCompleteResult; readonly outcome: object }[] = [
    { answer: 'alone in a fence', result: completion(`\n${FENCE}json\n${REPLY}\n${FENCE}\n`), outcome: COLORS },
    { answer: 'in a fence between prose', result: completion(`The colors are:\n${FENCE}json\n${REPLY}\n${FENCE}\nDone.`), outcome: COLORS },
    { answer: 'in the first of two fences', result: completion(`${FENCE}json\r\n${REPLY}\r\n${FENCE}\nNotes:\n${FENCE}text\nDraft\n${FENCE}`), outcome: COLORS },
    { answer: 'fenced though the host applied the schema', result: completion(`${FENCE}json\n${REPLY}\n${FENCE}`, true), outcome: INVALID },
    { answer: 'outside the bounds of its schema', result: completion('{"count":3,"names":["a","b"],"shares":[]}', true), outcome: INVALID },
];

const ENDS: readonly { readonly end: string; readonly result: ModelForkResult; readonly outcome: object }[] = [
    { end: 'a rate limit', result: { isAnswered: false, reason: 'api-error', status: 429, error: 'rate_limit', model: 'sample', usage }, outcome: { failure: { _tag: 'RateLimitError' } } },
    { end: 'an error with no status', result: { isAnswered: false, reason: 'api-error', status: null, error: 'server_error', model: 'sample', usage }, outcome: { failure: { _tag: 'InternalProviderError' } } },
    { end: 'an empty reply', result: { isAnswered: false, reason: 'empty-reply', model: 'sample', usage }, outcome: { value: { text: '', tokens: 7 } } },
    { end: 'no conversation to continue', result: { isAnswered: false, reason: 'nothing-to-fork' }, outcome: { failure: { _tag: 'InvalidUserInputError' } } },
];

// --- [TESTS] ---------------------------------------------------------------------------

it('asks for a structured answer in the keywords the API takes, and decodes it to the original shape', async ($, on) => {
    const schemas = new Recorder<string>();
    on('model.complete', (_, { schema }) => {
        schemas.add(Formatter.formatJson(schema));
        return { value: completion(REPLY, true) };
    });

    expect(await operate($, 'LanguageModel.colors', MODEL)).toStrictEqual(COLORS);
    expect(schemas.entries[0]).toContain('"properties"');
    expect(schemas.entries[0]).not.toMatch(/"(?:exclusiveMaximum|exclusiveMinimum|maxItems|maxLength|maximum|minItems|minLength|minimum|propertyNames)"|"additionalProperties":(?!false)/v);
});

it('reads the JSON of an answer out of its fence only where the host applied no schema', async ($, on) => {
    const results = ANSWERS.values();
    on('model.complete', () => ({ value: results.next().value?.result ?? completion('') }));
    const outcomes = await Array.fromAsync(ANSWERS, async ({ answer }) => ({ answer, ...(await operate($, 'LanguageModel.colors', MODEL)) }));

    expect(outcomes).toMatchObject(ANSWERS.map(({ answer, outcome }) => ({ answer, ...outcome })));
});

it('tells each way a fork of the conversation ends without text', async ($, on) => {
    const results = ENDS.values();
    on('model.fork', () => ({ value: results.next().value?.result ?? completion('') }));
    const outcomes = await Array.fromAsync(ENDS, async ({ end }) => ({ end, ...(await operate($, 'LanguageModel.text')) }));

    expect(outcomes).toMatchObject(ENDS.map(({ end, outcome }) => ({ end, ...outcome })));
});

it('asks the model named, or a fork of the conversation where none is', async ($, on) => {
    const answer = { value: { text: 'blue', tokens: 7 } };
    on('model.complete', () => ({ value: completion('named') }));
    on('model.fork', () => ({ value: completion('blue') }));

    expect(await operate($, 'LanguageModel.text', MODEL)).toStrictEqual({ value: { text: 'named', tokens: 7 } });
    expect(await operate($, 'LanguageModel.text', { effort: 'low' })).toStrictEqual(answer);
    expect(await operate($, 'LanguageModel.text')).toStrictEqual(answer);
});
