import { assert, it } from '@effect/vitest';
import { Effect, Option, Result, Schema } from 'effect';
import { vi } from 'vitest';
import { Host } from '#/fake-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { dom, hosted, object } = Host;
const { Handlers } = await import('@rasm/indesign/requests/handlers');
const { RequestPayloads } = await import('@rasm/indesign/requests/payloads');

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect.each([
    { name: 'success', search: () => [dom('Text', '/story[0]/text[2]', { contents: 'needle', parentTextFrames: [] })], expected: Result.succeed({ count: { matches: 1, changes: Option.none() }, matches: [{ specifier: '/story[0]/text[2]', text: Option.some('needle'), page: Option.none() }] }) },
    {
        name: 'host failure',
        search: () => {
            throw new Error('host search failed');
        },
        expected: Result.fail({ tag: 'ObjectModelError', subject: 'Text search of /story[0]' }),
    },
])('resets and restores all text find/change preferences after $name', ({ search, expected }) => {
    const find = dom('FindTextPreference', '/findTextPreferences', { findWhat: 'old query' });
    const change = dom('ChangeTextPreference', '/changeTextPreferences', { changeTo: 'old replacement' });
    const options = dom('FindChangeTextOption', '/findChangeTextOptions', { caseSensitive: false });
    const reset = vi.fn<(member: string) => void>();
    const app = {
        get findTextPreferences() {
            return find;
        },
        set findTextPreferences(_: unknown) {
            reset('find');
            find.findWhat = '';
        },
        get changeTextPreferences() {
            return change;
        },
        set changeTextPreferences(_: unknown) {
            reset('change');
            change.changeTo = '';
        },
        get findChangeTextOptions() {
            return options;
        },
        set findChangeTextOptions(_: unknown) {
            reset('options');
            options.caseSensitive = false;
        },
    };
    const findText = vi.fn<() => unknown>(() => {
        assert.deepStrictEqual([find.findWhat, change.changeTo, options.caseSensitive], ['needle', '', true]);
        return search();
    });
    const scope = object('Story', '/story[0]', {
        findText,
        changeText: () => {
            throw new Error('unexpected change');
        },
    });
    const query = Schema.decodeSync(RequestPayloads.FindChange)({ mode: 'Text', scope: '/story[0]', find: { findWhat: 'needle' }, options: { caseSensitive: true } });
    return hosted(
        Effect.gen(function* () {
            const result = yield* Effect.result(Handlers.findChange(query));
            assert.deepStrictEqual<Result.Result<unknown, unknown>>(
                Result.mapError(result, (error) => ({ tag: error._tag, subject: error.subject })),
                expected,
            );
            assert.strictEqual(findText.mock.calls.length, 1);
            assert.deepStrictEqual([find.findWhat, change.changeTo, options.caseSensitive], ['old query', 'old replacement', false]);
            assert.deepStrictEqual(reset.mock.calls.flat(), ['find', 'options', 'change', 'change', 'options', 'find']);
        }),
        Object.defineProperty(app, 'doScript', { value: () => scope }),
    );
});
