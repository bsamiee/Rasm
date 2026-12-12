import { assert, it } from '@effect/vitest';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { FontFallback } from '@rasm/typography/font/fallback';
import { TypeScale } from '@rasm/typography/scale';
import { Appearance } from '@rasm/web-ui/appearance';
import { ErrorSummary } from '@rasm/web-ui/form/error-summary';
import { SpatialNavigation } from '@rasm/web-ui/interaction/spatial-navigation';
import { Messages } from '@rasm/web-ui/messages';
import { Theme } from '@rasm/web-ui/theme';
import { Duration, Effect, Option, Record, Result, Schema } from 'effect';
import { type AtRule, type ChildNode, type Declaration, parse, type Rule } from 'postcss';
import { describe } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const theme = {
    color: ColorScheme.default,
    type: TypeScale.make({
        progression: { _tag: 'Fluid', width: { min: 320, max: 1280 }, size: { min: 16, max: 20 }, ratio: { min: 1.2, max: 1.25 }, relativeTo: 'viewport-width' },
        range: { negative: 2, positive: 3 },
        leading: [
            { size: 16, ratio: 1.5 },
            { size: 40, ratio: 1.2 },
        ],
        tracking: [
            { size: 16, em: 0 },
            { size: 40, em: -0.02 },
        ],
    }),
    fonts: {
        body: { families: [String.raw`A"pec\Lab`, 'sans-serif'], fallback: FontFallback.make({ local: ['Test"Font'], sizeAdjust: 1.05, ascentOverride: 0.8, descentOverride: 0.2, lineGapOverride: 0 }) },
        heading: { families: ['Heading\nFont', 'serif'] },
        code: { families: ['ui-monospace', 'Mono'] },
    },
    space: { ratio: 2, steps: { negative: 3, positive: 2 }, pairs: [[-3, 2]] },
    radius: 0.5,
    motion: { base: Duration.millis(200), ratio: 2, steps: 3, bounce: 0.4 },
    elevation: { levels: 3, ratio: 2, strength: 0.125 },
    layers: ['underlay', 'raised', 'sticky'],
    containers: { measure: 42, columns: 4 },
} satisfies Parameters<typeof Theme.make>[0];

// --- [MODELS] --------------------------------------------------------------------------

const form = Schema.Struct({
    contact: Schema.Struct({ email: Schema.String.check(Schema.isPattern(/@/u, { expected: 'email contains @' })) }),
    guests: Schema.Array(Schema.Struct({ age: Schema.Int.check(Schema.isGreaterThanOrEqualTo(18, { expected: 'adult age' })) })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const rect = (left: number, top: number) => ({ left, top, right: left + 10, bottom: top + 10 });

const rules = (nodes: readonly ChildNode[], name: string) => nodes.filter((node): node is AtRule => node.type === 'atrule' && node.name === name);

const declarations = (nodes: readonly ChildNode[]) => Record.fromEntries(nodes.filter((node): node is Declaration => node.type === 'decl').map(({ prop, value }) => [prop, value] as const));

const rootTokens = (nodes: readonly ChildNode[]) => declarations(nodes.filter((node): node is Rule => node.type === 'rule' && node.selector === ':root').flatMap((node) => node.nodes));

const token = (tokens: Readonly<Record<string, string>>, name: string) => Option.getOrThrow(Record.get(tokens, name));

const atRuleNodes = (nodes: readonly ChildNode[], name: string, params: string) =>
    rules(nodes, name)
        .filter((rule) => rule.params === params)
        .flatMap(({ nodes: children = [] }) => children);

const tokenNodes = (nodes: readonly ChildNode[]) => atRuleNodes(nodes, 'layer', 'tokens');

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('theme contract', () => {
    it.effect.each([
        { name: 'space must supply all stylesheet steps', patch: { space: { ...theme.space, steps: { negative: 2, positive: 2 } } }, violation: 'space' },
        { name: 'custom pair must use available steps', patch: { space: { ...theme.space, pairs: [[-4, 2]] as const } }, violation: 'space' },
        { name: 'motion bounce excludes one', patch: { motion: { ...theme.motion, bounce: 1 } }, violation: 'motion' },
        { name: 'elevation supplies at least three shadows', patch: { elevation: { ...theme.elevation, levels: 2 } }, violation: 'elevation' },
        { name: 'named layers must support sticky surfaces', patch: { layers: ['raised'] as const }, violation: 'layers' },
        { name: 'container breakpoints start at two columns', patch: { containers: { ...theme.containers, columns: 1 } }, violation: 'containers' },
        { name: 'radius cannot be negative', patch: { radius: -0.25 }, violation: 'radius' },
    ])(
        '$name',
        Effect.fnUntraced(function* ({ patch, violation }) {
            const issue = yield* Effect.flip(Theme.makeEffect({ ...theme, ...patch }));
            assert.strictEqual(ErrorSummary.lines(issue)[0]?.path[0], violation);
        }),
    );

    it('emits a cascade, typed lengths, fluid spacing, typography, stacking and container breakpoints', () => {
        const css = Theme.make(theme).toCss().pipe(Result.getOrThrow, parse);
        const tokens = rootTokens(tokenNodes(css.nodes));
        assert.strictEqual(rules(css.nodes, 'layer')[0]?.params, 'reset, tokens, base, vendor, components, motion, app');
        assert.deepInclude(tokens, {
            '--radius': 'calc(var(--text-0) * 0.5)',
            '--focus-ring': '2px',
            '--font-code': 'ui-monospace, "Mono"',
            '--font-body': String.raw`"A\22 pec\5c Lab", "A\22 pec\5c Lab fallback", sans-serif`,
            '--font-heading': String.raw`"Heading\a Font", serif`,
            '--layer-raised': '2',
            '--layer-sticky': '3',
            '--measure': '42ch',
            '--shadow-3': '0 calc(var(--text-0) * 0.5) calc(var(--text-0) * 1) var(--color-shadow)',
        });
        assert.strictEqual(tokens['--space-s'], 'clamp(1rem, 0.9167rem + 0.4167vw, 1.25rem)');
        assert.strictEqual(tokens['--space-3xs-l'], 'clamp(0.125rem, -1.5rem + 8.125vw, 5rem)');
        assert.match(token(tokens, '--text-0'), /^clamp\(/u);
        assert.deepStrictEqual(
            rules(css.nodes, 'custom-media').map(({ params }) => params),
            ['--columns-2 (width >= 84ch)', '--columns-3 (width >= 126ch)', '--columns-4 (width >= 168ch)'],
        );
        assert.deepStrictEqual(declarations(atRuleNodes(css.nodes, 'property', '--radius')), {
            syntax: "'<length>'",
            inherits: 'true',
            'initial-value': '0px',
        });
        assert.strictEqual(declarations(atRuleNodes(css.nodes, 'font-face', ''))['src'], String.raw`local("Test\22 Font")`);
    });

    it('geometrically spaces motion durations and removes only spatial motion under reduced motion', () => {
        const sheet = Theme.make(theme).toCss().pipe(Result.getOrThrow, parse);
        const nodes = tokenNodes(sheet.nodes);
        const tokens = rootTokens(nodes);
        assert.match(token(tokens, '--ease-effects'), /^linear\(/u);
        assert.match(token(tokens, '--ease-spatial'), /^linear\(/u);
        assert.notStrictEqual(tokens['--ease-effects'], tokens['--ease-spatial']);
        const errors = ['effects', 'spatial'].map((family) => {
            const duration = (step: number) => Number.parseFloat(token(tokens, `--duration-${family}-${step}`));
            return { positive: duration(1) > 0, secondMatchesRatio: Math.abs(duration(2) - 2 * duration(1)) <= 1, thirdMatchesRatio: Math.abs(duration(3) - 4 * duration(1)) <= 2 };
        });
        assert.deepStrictEqual(errors, [
            { positive: true, secondMatchesRatio: true, thirdMatchesRatio: true },
            { positive: true, secondMatchesRatio: true, thirdMatchesRatio: true },
        ]);
        assert.deepStrictEqual(rootTokens(atRuleNodes(nodes, 'media', '(prefers-reduced-motion: reduce)')), {
            '--duration-spatial-1': '0s',
            '--duration-spatial-2': '0s',
            '--duration-spatial-3': '0s',
        });
    });
});

describe('localization and appearance', () => {
    const messages = Messages.make(
        'en',
        { heading: 'Default', items: { one: (count: string) => `${count} file`, other: (count: string) => `${count} files` }, summary: ({ list }: { readonly list: string }) => list },
        {
            'zh-Hant': { heading: 'Traditional', items: { other: (count) => count }, summary: ({ list }) => list },
            'zh-TW': { heading: 'Taiwan', items: { other: (count) => count }, summary: ({ list }) => list },
            zh: { heading: 'Chinese', items: { other: (count) => count }, summary: ({ list }) => list },
        },
    );

    it.each([
        ['zh-TW-u-nu-latn', 'Taiwan'],
        ['zh-Hant-HK', 'Traditional'],
        ['zh-CN', 'Chinese'],
        ['de-DE', 'Default'],
    ])('resolves locale %s through regional, script and source fallbacks', (locale, heading) => {
        assert.strictEqual(messages(new Intl.Locale(locale)).heading, heading);
    });

    it('formats fallback plurals and list templates in the source language', () => {
        const fallback = messages(new Intl.Locale('de-DE'));
        assert.deepStrictEqual([fallback.items(1), fallback.items(1234), fallback.summary({ list: ['doors', 'windows', 'walls'] })], ['1 file', '1,234 files', 'doors, windows, and walls']);
    });

    it.each([
        [0, 'لم يُحدَّد أي عنصر'],
        [1, 'عنصر واحد محدد'],
        [2, 'عنصران محددان'],
        [3, '٣ عناصر محددة'],
        [11, '١١ عنصرًا محددًا'],
        [100, '١٠٠ عنصر محدد'],
    ])('selects the Arabic CLDR plural for %i', (count, expected) => {
        assert.strictEqual(Messages.builtin(new Intl.Locale('ar-EG')).selected(count), expected);
    });

    it('formats Persian counts in Persian digits and English counts in English digits', () => {
        assert.strictEqual(Messages.builtin(new Intl.Locale('fa-IR')).selected(123), '۱۲۳ مورد انتخاب شد');
        assert.strictEqual(Messages.builtin(new Intl.Locale('en-GB')).selected(123), '123 selected');
    });

    it.each([
        [{ Appearance: '"dark"' }, 'dark'],
        [{ Appearance: '"light"' }, 'light'],
        [{ Appearance: '"light dark"' }, 'light dark'],
        [{ Appearance: 'dark' }, 'light dark'],
        [{ Appearance: '"sepia"' }, 'light dark'],
        [{}, 'light dark'],
    ])('decodes the appearance cookie %j into the initial preference', (cookies, preference) => {
        assert.strictEqual(Appearance.initial({ cookies })[1], preference);
    });
});

describe('spatial geometry', () => {
    const grid = [rect(0, 0), rect(20, 0), rect(40, 0), rect(0, 20), rect(20, 20), rect(40, 20)];

    it.prop(
        'selects the adjacent row or column and the row/grid endpoints regardless of translation and spacing',
        {
            x: Schema.Int.check(Schema.isBetween({ minimum: -500, maximum: 500 })),
            y: Schema.Int.check(Schema.isBetween({ minimum: -500, maximum: 500 })),
            width: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 100 })),
            height: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 100 })),
            gapX: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 50 })),
            gapY: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 50 })),
        },
        ({ x, y, width, height, gapX, gapY }) => {
            const cells = Array.from({ length: 6 }, (_, index) => {
                const left = x + (index % 3) * (width + gapX);
                const top = y + Math.floor(index / 3) * (height + gapY);
                return { left, top, right: left + width, bottom: top + height };
            });
            const moves = [
                [4, 'left', 3],
                [1, 'right', 2],
                [4, 'up', 1],
                [1, 'down', 4],
                [4, 'rowStart', 3],
                [4, 'rowEnd', 5],
                [4, 'gridStart', 0],
                [1, 'gridEnd', 5],
            ] as const;
            assert.deepStrictEqual(
                moves.map(([at, move]) => SpatialNavigation.move(cells, at, move)),
                moves.map((move) => Option.some(move[2])),
            );
        },
        { arbitrary: { seed: 1729 } },
    );

    it.each([
        [0, 'left'],
        [5, 'down'],
        [0, 'gridStart'],
        [9, 'right'],
    ] as const)('has no move from %i toward %s', (at, move) => {
        assert.deepStrictEqual(SpatialNavigation.move(grid, at, move), Option.none());
    });

    it('prefers a deeply aligned horizontal candidate over a nearby diagonal and breaks ties by document order', () => {
        const candidates = [rect(0, 0), rect(12, 14), rect(70, 0), rect(70, 0)];
        assert.deepStrictEqual(SpatialNavigation.move(candidates, 0, 'right'), Option.some(2));
        assert.deepStrictEqual(SpatialNavigation.move([rect(0, 0), rect(5, 0)], 0, 'right'), Option.none());
    });
});

describe('schema issue paths', () => {
    it('preserves nested object and array locations rather than addressing errors by flattened names', () => {
        const failure = Schema.decodeResult(form, { errors: 'all' })({ contact: { email: 'missing' }, guests: [{ age: 19 }, { age: 14 }] }).pipe(Result.flip, Result.getOrThrow);
        assert.deepStrictEqual(ErrorSummary.lines(failure.issue), [
            { path: ['contact', 'email'], message: 'Expected email contains @' },
            { path: ['guests', 1, 'age'], message: 'Expected adult age' },
        ]);
        assert.deepStrictEqual(ErrorSummary.at(failure.issue, ['guests', 1, 'age']), ['Expected adult age']);
        assert.deepStrictEqual(ErrorSummary.at(failure.issue, ['guests', '1', 'age']), []);
    });
});
