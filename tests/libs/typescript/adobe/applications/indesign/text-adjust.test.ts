import { assert, it } from '@effect/vitest';
import { Effect, Option } from 'effect';
import { vi } from 'vitest';
import { Host } from '#/host';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { collection, dom, hosted } = Host;
const { InDesign } = await import('@rasm/indesign/scripting/application');
const { adjust } = await import('@rasm/indesign/text/adjust');

const text = (characters: readonly (readonly [string, number])[], points: readonly (readonly [string, number])[]) => {
    const glyphs = characters.map(([contents, extent]) => ({ contents, horizontalOffset: 10, endHorizontalOffset: 10 + extent }));
    const insertions = points.map(([kerningMethod, kerningValue], index) => dom('InsertionPoint', `/story[0]/insertionPoint[${index}]`, { kerningMethod, kerningValue }));
    const container = { characters: collection(glyphs), insertionPoints: { ...collection(insertions), everyItem: () => ({ kerningMethod: points.map(([method]) => method) }) } };
    const runs = [
        dom('TextStyleRange', '/story[0]/textStyleRange[0]', { pointSize: 10, tracking: -5, baselineShift: 2, xOffsetDiacritic: 50, yOffsetDiacritic: -100 }),
        dom('TextStyleRange', '/story[0]/textStyleRange[1]', { pointSize: 20, tracking: 17, baselineShift: -6, xOffsetDiacritic: -25, yOffsetDiacritic: 300 }),
    ];
    const target = dom('Text', '/story[0]/text[0]', { parentTextFrames: [], textStyleRanges: collection(runs), insertionPoints: { lastItem: () => ({ parent: container, index: characters.length }) } });
    return { target: Option.liftPredicate(target, InDesign.text).pipe(Option.getOrThrowWith(() => new Error('invalid text fixture'))), runs, insertions };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('applies relative tracking and mark shifts per run, and scales baseline shift by each point size', () => {
    const { target, runs } = text([], []);
    return hosted(
        Effect.gen(function* () {
            const written = yield* adjust(target, { tracking: 0.025, baselineShift: 0.3, marks: { x: -0.075, y: 0.02 } });
            assert.sameMembers(written, ['tracking', 'baselineShift', 'xOffsetDiacritic', 'yOffsetDiacritic']);
            assert.deepStrictEqual(
                runs.map(({ tracking, baselineShift, xOffsetDiacritic, yOffsetDiacritic }) => [tracking, baselineShift, xOffsetDiacritic, yOffsetDiacritic]),
                [
                    [20, 5, -25, -80],
                    [42, 0, -100, 320],
                ],
            );
        }),
    );
});

it.effect.each([
    {
        name: 'LTR letter',
        glyphs: [
            ['a', 4],
            ['b', 5],
        ],
        expected: [0, 0, 65],
    },
    {
        name: 'RTL letter',
        glyphs: [
            ['ب', -4],
            ['ت', -5],
        ],
        expected: [0, 0, 65],
    },
    {
        name: 'separator',
        glyphs: [
            ['a', 4],
            [' ', 3],
        ],
        expected: [0, 0, 65],
    },
    {
        name: 'default ignorable before base',
        glyphs: [
            ['\u200C', 0],
            ['b', 5],
        ],
        expected: [0, 0, 65],
    },
    {
        name: 'zero-width nonseparator before base',
        glyphs: [
            ['a', 0],
            ['b', 5],
        ],
        expected: [0, 40, 25],
    },
    {
        name: 'LTR combining mark',
        glyphs: [
            ['a', 5],
            ['́', 1],
        ],
        expected: [0, 40, 25],
    },
] as const)('adjusts the gap following a $name', ({ glyphs, expected }) => {
    const { target, insertions } = text(glyphs, [
        ['Manual', 0],
        ['Manual', 0],
        ['Manual', 25],
    ]);
    return hosted(
        Effect.gen(function* () {
            assert.deepStrictEqual(yield* adjust(target, { kerning: 0.04 }), ['kerningValue']);
            assert.deepStrictEqual(
                insertions.map(({ kerningValue }) => kerningValue),
                [...expected],
            );
        }),
    );
});

it.effect.each([
    {
        glyphs: [
            ['ب', -3],
            ['ِ', -1],
        ],
        name: 'RTL combining mark',
    },
    {
        glyphs: [
            ['a', 4],
            ['́', 0],
        ],
        name: 'zero-width final mark',
    },
    { glyphs: [['́', 2]], name: 'mark with no base' },
    { glyphs: [], name: 'empty container' },
] as const)('refuses an ambiguous kerned gap for $name', ({ glyphs }) => {
    const { target } = text(glyphs, []);
    return hosted(
        Effect.gen(function* () {
            assert.include(yield* Effect.flip(adjust(target, { kerning: 0.01 })), { _tag: 'SearchError', subject: 'kerned gap' });
        }),
    );
});

it.effect('carries non-manual nonzero kerning backward until a manual gap', () => {
    const { target, insertions } = text(
        [
            ['a', 3],
            ['b', 4],
            ['c', 6],
            ['d', 5],
        ],
        [
            ['Manual', 0],
            ['Metrics', 12],
            ['Manual', 8],
            ['Optical', -17],
            ['Metrics', 30],
        ],
    );
    const writes = insertions.map((point) => {
        const written = vi.fn<(value: number) => void>();
        const original = point.kerningValue;
        Object.defineProperty(point, 'kerningValue', {
            get: () => written.mock.lastCall?.[0] ?? original,
            set: written,
        });
        return written;
    });
    return hosted(
        Effect.gen(function* () {
            yield* adjust(target, { kerning: -0.05 });
            assert.deepStrictEqual(
                writes.map(({ mock }) => mock.calls.flat()),
                [[], [], [], [-17], [-20]],
            );
        }),
        { translateKeyString: () => 'Manual' },
    );
});

it.effect('rejects kerning on text defaults without writing tracking', () => {
    const target = Option.liftPredicate(dom('TextDefault', '/', { pointSize: 12, tracking: 8, baselineShift: 0, xOffsetDiacritic: 0, yOffsetDiacritic: 0 }), InDesign.textDefault).pipe(Option.getOrThrowWith(() => new Error('invalid text default fixture')));
    return hosted(
        Effect.gen(function* () {
            assert.include(yield* Effect.flip(adjust(target, { kerning: 0.01, tracking: 0.02 })), { _tag: 'SearchError', subject: 'text range' });
            assert.strictEqual(target.tracking, 8);
        }),
    );
});
