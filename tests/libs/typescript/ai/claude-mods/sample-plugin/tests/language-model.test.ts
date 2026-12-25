import type { ModelCompleteResult, ModelForkResult } from 'claude-code';
import { expect } from 'claude-code/testing';
import { Formatter } from 'effect';
import { evaluate } from '#/sample-plugin/tests/evaluate';
import { it } from '#/sample-plugin/tests/it';
import { Recorder } from '#/sample-plugin/tests/recorder';

// --- [FIXTURES] ------------------------------------------------------------------------

const usage = { input_tokens: 3, output_tokens: 7, cache_read_input_tokens: 0, cache_creation_input_tokens: 0 };
const answered = (text: string, isSchemaApplied = false): ModelCompleteResult => ({ isAnswered: true, text, isSchemaApplied, model: 'sample', usage });
const FENCE = '```';
const REPLY = '{"count":3,"names":["blue","green"],"shares":[{"0":"blue","1":0.25}]}';
const COLORS = { value: { count: 3, names: ['blue', 'green'], shares: { blue: 0.25 } } };
const INVALID = { failure: { _tag: 'StructuredOutputError' } };
const MODEL = { model: 'sample' };

// --- [TESTS] ---------------------------------------------------------------------------

it('asks for a structured answer in the keywords the API takes, and decodes it to the original shape', async ($, on) => {
    const asked = new Recorder<string>();
    on('model.complete', (_, { schema }) => {
        asked.add(Formatter.formatJson(schema));
        return { value: answered(REPLY, true) };
    });

    expect(await evaluate($, 'LanguageModel.colors', MODEL)).toStrictEqual(COLORS);
    expect(asked.entries[0]).toContain('"properties"');
    expect(asked.entries[0]).not.toMatch(/"(?:exclusiveMaximum|exclusiveMinimum|maxItems|maxLength|maximum|minItems|minLength|minimum|propertyNames)"|"additionalProperties":(?!false)/v);
});

const ANSWERS: readonly { readonly answer: string; readonly result: ModelCompleteResult; readonly outcome: object }[] = [
    { answer: 'alone in a fence', result: answered(`\n${FENCE}json\n${REPLY}\n${FENCE}\n`), outcome: COLORS },
    { answer: 'in a fence between prose', result: answered(`The colors are:\n${FENCE}json\n${REPLY}\n${FENCE}\nDone.`), outcome: COLORS },
    { answer: 'in the first of two fences', result: answered(`${FENCE}json\r\n${REPLY}\r\n${FENCE}\nNotes:\n${FENCE}text\nDraft\n${FENCE}`), outcome: COLORS },
    { answer: 'fenced though the host applied the schema', result: answered(`${FENCE}json\n${REPLY}\n${FENCE}`, true), outcome: INVALID },
    { answer: 'outside the bounds of its schema', result: answered('{"count":3,"names":["a","b"],"shares":[]}', true), outcome: INVALID },
];

it('reads the JSON of an answer out of its fence only where the host applied no schema', async ($, on) => {
    const results = ANSWERS.values();
    on('model.complete', () => ({ value: results.next().value?.result ?? answered('') }));
    const outcomes = await Array.fromAsync(ANSWERS, async ({ answer }) => ({ answer, ...(await evaluate($, 'LanguageModel.colors', MODEL)) }));

    expect(outcomes).toMatchObject(ANSWERS.map(({ answer, outcome }) => ({ answer, ...outcome })));
});

const ENDS: readonly { readonly end: string; readonly result: ModelForkResult; readonly outcome: object }[] = [
    { end: 'a rate limit', result: { isAnswered: false, reason: 'api-error', status: 429, error: 'rate_limit', model: 'sample', usage }, outcome: { failure: { _tag: 'RateLimitError' } } },
    { end: 'an error with no status', result: { isAnswered: false, reason: 'api-error', status: null, error: 'server_error', model: 'sample', usage }, outcome: { failure: { _tag: 'InternalProviderError' } } },
    { end: 'an empty reply', result: { isAnswered: false, reason: 'empty-reply', model: 'sample', usage }, outcome: { value: { text: '', tokens: 7 } } },
    { end: 'no conversation to continue', result: { isAnswered: false, reason: 'nothing-to-fork' }, outcome: { failure: { _tag: 'InvalidUserInputError' } } },
];

it('tells each way a fork of the conversation ends without text', async ($, on) => {
    const results = ENDS.values();
    on('model.fork', () => ({ value: results.next().value?.result ?? answered('') }));
    const outcomes = await Array.fromAsync(ENDS, async ({ end }) => ({ end, ...(await evaluate($, 'LanguageModel.text')) }));

    expect(outcomes).toMatchObject(ENDS.map(({ end, outcome }) => ({ end, ...outcome })));
});

it('asks the model named, or a fork of the conversation where none is', async ($, on) => {
    const answer = { value: { text: 'blue', tokens: 7 } };
    on('model.complete', () => ({ value: answered('named') }));
    on('model.fork', () => ({ value: answered('blue') }));

    expect(await evaluate($, 'LanguageModel.text', MODEL)).toStrictEqual({ value: { text: 'named', tokens: 7 } });
    expect(await evaluate($, 'LanguageModel.text', { effort: 'low' })).toStrictEqual(answer);
    expect(await evaluate($, 'LanguageModel.text')).toStrictEqual(answer);
});
