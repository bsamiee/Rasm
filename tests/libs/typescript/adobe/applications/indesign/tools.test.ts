import { assert } from '@effect/vitest';
import { InDesignTools } from '@rasm/indesign/tools';
import { Effect, Option, Stream, Struct } from 'effect';
import { vi } from 'vitest';
import { FakeInDesign } from '#/fake-indesign';

// --- [TESTS] ---------------------------------------------------------------------------

FakeInDesign.suite('InDesignTools', (it) => {
    it.effect.each([
        {
            outcome: 'a match',
            search: () => [FakeInDesign.domObject('Text', '/story[0]/text[2]', { contents: 'first needle', parentTextFrames: [] }), FakeInDesign.domObject('Text', '/story[0]/text[9]', { contents: 'second needle', parentTextFrames: [] })],
            expected: { count: { matches: 2, changes: Option.none() }, matches: [{ specifier: '/story[0]/text[9]', text: Option.some('second needle'), page: Option.none() }] },
        },
        {
            outcome: 'a refused search',
            search: () => {
                throw new Error('host search failed');
            },
            expected: { tag: 'ObjectModelError', reason: 'Refused', subject: 'Text search of /story[0]' } as const,
        },
    ])(
        'searches under the requested preferences alone, and restores every text preference after $outcome',
        Effect.fnUntraced(function* ({ search, expected }) {
            const { app } = yield* FakeInDesign;
            const find = FakeInDesign.domObject('FindTextPreference', '/findTextPreferences', { findWhat: 'old query' });
            const change = FakeInDesign.domObject('ChangeTextPreference', '/changeTextPreferences', { changeTo: 'old replacement' });
            const options = FakeInDesign.domObject('FindChangeTextOption', '/findChangeTextOptions', { caseSensitive: false });
            const searched = vi.fn<(held: readonly unknown[]) => unknown>(search);
            const scope = FakeInDesign.domObject('Story', '/story[0]', { findText: () => searched([find.findWhat, change.changeTo, options.caseSensitive]), changeText: () => [] });
            Object.defineProperties(app, {
                doScript: { value: () => scope },
                findTextPreferences: {
                    get: () => find,
                    set: () => {
                        Object.assign(find, { findWhat: '' });
                    },
                },
                changeTextPreferences: {
                    get: () => change,
                    set: () => {
                        Object.assign(change, { changeTo: '' });
                    },
                },
                findChangeTextOptions: {
                    get: () => options,
                    set: () => {
                        Object.assign(options, { caseSensitive: false });
                    },
                },
            });
            const outcome = yield* InDesignTools.pipe(
                Effect.flatMap((tools) => tools.handle('find_change', { mode: 'Text', scope: '/story[0]', find: { findWhat: 'needle' }, options: { caseSensitive: true }, slice: { offset: 1, limit: 1 } })),
                Stream.unwrap,
                Stream.runHead,
                Effect.flatMap(Effect.fromOption),
                Effect.map(Struct.get('result')),
                Effect.provide(InDesignTools.layer),
                Effect.catchTag('ObjectModelError', ({ _tag, reason, subject }) => Effect.succeed({ tag: _tag, reason: reason._tag, subject })),
            );
            assert.deepStrictEqual(searched.mock.calls, [[['needle', '', true]]]);
            assert.deepStrictEqual([find.findWhat, change.changeTo, options.caseSensitive], ['old query', 'old replacement', false]);
            assert.deepStrictEqual(outcome, expected);
        }),
    );
});
