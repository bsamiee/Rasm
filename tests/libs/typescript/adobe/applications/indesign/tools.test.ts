import { assert } from '@effect/vitest';
import { InDesignTools } from '@rasm/indesign/tools';
import { Array, Effect, Option, Predicate, Schema, Stream, Struct } from 'effect';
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
            const searched = vi.fn<(matches: readonly unknown[]) => unknown>(search);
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

    it.effect(
        'changes and counts the matches on a locked layer the search was told to find',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            const stories = [
                { locked: false, contents: 'lot 1, lot 2' },
                { locked: true, contents: 'lot 3' },
            ];
            const options = FakeInDesign.domObject('FindChangeGrepOption', '/findChangeGrepOptions', { includeLockedStoriesForFind: false, includeLockedLayersForFind: false });
            const search = () => stories.filter(({ locked }) => !locked || options.includeLockedLayersForFind).flatMap(({ contents }) => contents.match(/lot \d/gv) ?? []);
            const scope = FakeInDesign.domObject('Document', '/document[0]', {
                createTOC: () => undefined,
                windows: { length: 0 },
                findGrep: () => search().map((contents, index) => FakeInDesign.domObject('Text', `/document[0]/text[${index}]`, { contents, parentTextFrames: [] })),
                changeGrep: () => {
                    stories
                        .filter(({ locked }) => !locked || options.includeLockedLayersForFind)
                        .forEach((story) => {
                            Object.assign(story, { contents: story.contents.replaceAll('lot', 'plot') });
                        });
                    return [];
                },
            });
            const find = FakeInDesign.domObject('FindGrepPreference', '/findGrepPreferences', { findWhat: '' });
            const change = FakeInDesign.domObject('ChangeGrepPreference', '/changeGrepPreferences', { changeTo: '' });
            Object.defineProperties(app, {
                findGrepPreferences: {
                    get: () => find,
                    set: () => {
                        Object.assign(find, { findWhat: '' });
                    },
                },
                changeGrepPreferences: {
                    get: () => change,
                    set: () => {
                        Object.assign(change, { changeTo: '' });
                    },
                },
                findChangeGrepOptions: {
                    get: () => options,
                    set: () => {
                        Object.assign(options, { includeLockedStoriesForFind: false, includeLockedLayersForFind: false });
                    },
                },
            });
            const { doScript } = app;
            Object.assign(app, { doScript: (body: unknown) => (Predicate.isFunction(body) ? doScript(body) : scope) });
            const { count } = yield* InDesignTools.pipe(
                Effect.flatMap((tools) => tools.handle('find_change', { mode: 'Grep', scope: '/document[0]', find: { findWhat: String.raw`lot (\d)` }, change: { changeTo: 'plot $1' }, options: { includeLockedLayersForFind: true } })),
                Stream.unwrap,
                Stream.runHead,
                Effect.flatMap(Effect.fromOption),
                Effect.map(Struct.get('result')),
                Effect.filterOrFail(Schema.is(InDesignTools.tools.find_change.successSchema)),
                Effect.provide(InDesignTools.layer),
            );
            assert.deepStrictEqual(count, { matches: 3, changes: Option.some(3) });
            assert.deepStrictEqual(Array.map(stories, Struct.get('contents')), ['plot 1, plot 2', 'plot 3']);
        }),
    );
});
