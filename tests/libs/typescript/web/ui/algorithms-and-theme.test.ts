import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { assert, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { FontFallback } from '@rasm/typography/font/fallback';
import { TypeScale } from '@rasm/typography/scale';
import { Appearance } from '@rasm/web-ui/appearance';
import { FocusStrip } from '@rasm/web-ui/collection/focus-strip';
import { ErrorSummary } from '@rasm/web-ui/form/error-summary';
import { KeyboardSession } from '@rasm/web-ui/interaction/keyboard-session';
import { SpatialNavigation } from '@rasm/web-ui/interaction/spatial-navigation';
import { Messages } from '@rasm/web-ui/messages';
import { Theme } from '@rasm/web-ui/theme';
import { ThemePlugin } from '@rasm/web-ui/theme.node';
import { Deferred, Duration, Effect, Exit, Fiber, Option, Record, Result, Schema } from 'effect';
import { KeyValueStore } from 'effect/persistence';
import { AtomRegistry } from 'effect/reactivity';
import { TestClock, TestSchema } from 'effect/testing';
import { type AtRule, type ChildNode, type Declaration, parse } from 'postcss';
import { build } from 'vite';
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

const encodePreferenceCookie = Schema.encodeSync(Schema.fromJsonString(Appearance.Preference));

const rect = (left: number, top: number) => ({ left, top, right: left + 10, bottom: top + 10 });

const rules = (nodes: readonly ChildNode[], name: string) => nodes.filter((node): node is AtRule => node.type === 'atrule' && node.name === name);

const declarations = (nodes: readonly ChildNode[]) =>
    Record.fromEntries(
        nodes
            .values()
            .filter((node) => node.type === 'decl')
            .map(({ prop, value }) => [prop, value] as const),
    );

const rootTokens = (nodes: readonly ChildNode[], selector = ':root') => declarations(nodes.flatMap((node) => (node.type === 'rule' && node.selector === selector ? node.nodes : [])));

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
        const built = Theme.make(theme);
        const css = built.toCss().pipe(Result.getOrThrow, parse);
        const tokens = rootTokens(tokenNodes(css.nodes));
        assert.strictEqual(rules(css.nodes, 'layer')[0]?.params, 'reset, tokens, base, vendor, components, motion, app');
        assert.deepInclude(tokens, {
            '--radius': 'calc(var(--text-0) * 0.5)',
            '--focus-ring': '2px',
            '--text-box-edge': 'cap alphabetic',
            '--font-code': 'ui-monospace, "Mono"',
            '--font-body': String.raw`"A\22 pec\5c Lab", "A\22 pec\5c Lab fallback", sans-serif`,
            '--font-heading': String.raw`"Heading\a Font", serif`,
            '--layer-raised': '2',
            '--layer-sticky': '3',
            '--measure': '42ch',
            '--shadow-3': '0 calc(var(--text-0) * 0.5) calc(var(--text-0) * 1) var(--color-shadow-key), 0 0 calc(var(--text-0) * 2) var(--color-shadow-ambient)',
        });
        assert.strictEqual(tokens['--space-s'], 'clamp(1rem, 0.9167rem + 0.4167vw, 1.25rem)');
        assert.strictEqual(tokens['--space-3xs-l'], 'clamp(0.125rem, -1.5rem + 8.125vw, 5rem)');
        assert.match(token(tokens, '--text-0'), /^clamp\(/u);
        assert.deepStrictEqual(built.mediaQueries(), ['--columns-2 (width >= 84ch)', '--columns-3 (width >= 126ch)', '--columns-4 (width >= 168ch)']);
        assert.deepStrictEqual(
            rules(css.nodes, 'custom-media').map(({ params }) => params),
            built.mediaQueries(),
        );
        assert.deepStrictEqual(declarations(atRuleNodes(css.nodes, 'property', '--radius')), {
            syntax: "'<length>'",
            inherits: 'true',
            'initial-value': '0px',
        });
        assert.strictEqual(declarations(atRuleNodes(css.nodes, 'font-face', ''))['src'], String.raw`local("Test\22 Font")`);
    });

    it('lowers theme queries without changing imports or overriding local definitions', async () => {
        const css = `@layer base, layout;
            @import "https://example.org/base;v=2.css" layer(base);
            @custom-media --columns-2 (width > 93ch);
            @media (--columns-2) { main { display: grid; } }
            @media (--columns-3) { nav { display: flex; } }`;
        const filter = { id: /^layout\.css$/u };
        const output = await build({
            configFile: false,
            logLevel: 'silent',
            plugins: [ThemePlugin(Theme.make(theme)), { name: 'fixture:layout', resolveId: { filter, handler: (id) => id }, load: { filter, handler: () => css } }],
            build: { write: false, cssMinify: false, rolldownOptions: { input: 'layout.css' } },
        });
        assert('output' in output);
        const asset = output.output.find((file) => file.fileName.endsWith('.css'));
        assert(asset?.type === 'asset');
        assert(typeof asset.source === 'string');
        const { nodes } = parse(asset.source);
        assert.deepStrictEqual(
            rules(nodes, 'import').map(({ params }) => params),
            ['"https://example.org/base;v=2.css" layer(base)'],
        );
        assert.deepStrictEqual(
            rules(nodes, 'media').map(({ params }) => params),
            ['(width > 93ch)', '(width >= 126ch)'],
        );
    });

    it('emits shadow-safe CSS without @property rules, supports static scales, and emits optional glass tokens', () => {
        const staticTheme = Theme.make({
            ...theme,
            type: TypeScale.make({
                progression: { _tag: 'Static', size: 16, ratio: 1.25 },
                range: { negative: 1, positive: 2 },
                leading: [{ size: 16, ratio: 1.4 }],
                tracking: [{ size: 16, em: 0 }],
            }),
            material: { backdrops: [Schema.decodeSync(Color.FromInput)('#000000'), Schema.decodeSync(Color.FromInput)('#ffffff')] },
        });
        const shadowCss = staticTheme.toShadowCss().pipe(Result.getOrThrow, parse);
        assert.deepStrictEqual(rules(shadowCss.nodes, 'property'), []);
        assert.deepStrictEqual(rules(shadowCss.nodes, 'custom-media'), []);
        const shadowTokens = rootTokens(tokenNodes(shadowCss.nodes), ':host, :host > [popover]');
        assert.strictEqual(shadowTokens['--space-s'], '1rem');
        assert.notInclude(token(shadowTokens, '--space-3xs'), 'NaN');
        assert.match(token(shadowTokens, '--glass-start'), /^light-dark\(/u);
        assert.match(token(shadowTokens, '--glass-hairline'), /^light-dark\(/u);
        assert.strictEqual(shadowTokens['--glass-saturate'], '1.75');

        const unlayered = staticTheme.toCss({ declarations: 'inline', layer: null }).pipe(Result.getOrThrow, parse);
        assert.deepStrictEqual(rules(unlayered.nodes, 'layer'), []);
        assert.deepStrictEqual(rules(unlayered.nodes, 'property'), []);
        assert.deepStrictEqual(rules(unlayered.nodes, 'custom-media'), []);
        assert.strictEqual(rootTokens(unlayered.nodes)['--space-s'], '1rem');
    });

    it('lets [data-surface="glass"] inherit Theme --glass-* tokens without clobbering them', () => {
        const surfaceCss = readFileSync(fileURLToPath(import.meta.resolve('@rasm/web-ui/styles/surface.css')), 'utf-8');
        const root = parse(surfaceCss);
        const directDecls = new Set<Declaration>();
        const allDecls = new Set<Declaration>();
        root.walkRules(/data-surface=['"]glass['"]/u, (rule) => {
            rule.nodes
                .filter((node): node is Declaration => node.type === 'decl')
                .forEach((decl) => {
                    directDecls.add(decl);
                });
            rule.walkDecls((decl) => {
                allDecls.add(decl);
            });
        });
        assert.isNotEmpty([...directDecls]);
        assert.isFalse(allDecls.values().some(({ prop }) => prop.startsWith('--glass-')));
        const direct = Record.fromEntries(directDecls.values().map(({ prop, value }) => [prop, value] as const));
        assert.include(token(direct, 'color'), 'var(--glass-ink,');
        assert.include(token(direct, 'border'), 'var(--glass-hairline,');
        assert.include(token(direct, 'box-shadow'), 'var(--glass-specular,');
        assert.include(token(direct, 'background'), 'var(--glass-start,');
        assert.isTrue(
            allDecls
                .values()
                .filter(({ prop }) => prop === 'background')
                .some(({ value }) => value.includes('var(--glass-opaque,')),
        );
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

    it.effect.prop(
        'preserves cascade and shadow-CSS invariants across arbitrary theme geometry parameters',
        {
            radius: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 4 })),
            focusRing: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 6 })),
            measure: Schema.Int.check(Schema.isBetween({ minimum: 30, maximum: 90 })),
            columns: Schema.Int.check(Schema.isBetween({ minimum: 2, maximum: 5 })),
        },
        Effect.fnUntraced(function* ({ radius, focusRing, measure, columns }) {
            const built = yield* Theme.makeEffect({ ...theme, radius, focusRing, containers: { measure, columns } });
            const pageCss = built.toCss().pipe(Result.getOrThrow, parse);
            const shadowCss = built.toShadowCss().pipe(Result.getOrThrow, parse);
            assert.strictEqual(rules(pageCss.nodes, 'layer')[0]?.params, 'reset, tokens, base, vendor, components, motion, app');
            assert.lengthOf(rules(pageCss.nodes, 'custom-media'), columns - 1);
            assert.deepStrictEqual(rules(shadowCss.nodes, 'property'), []);
            assert.deepStrictEqual(rules(shadowCss.nodes, 'custom-media'), []);
            assert.strictEqual(rootTokens(tokenNodes(shadowCss.nodes), ':host, :host > [popover]')['--focus-ring'], `${focusRing}px`);
        }),
        { arbitrary: { seed: 2026 } },
    );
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

    it('memoizes message tables across distinct Intl.Locale instances with the same baseName', () => {
        assert.strictEqual(messages(new Intl.Locale('zh-TW')), messages(new Intl.Locale('zh-TW')));
    });

    it('formats fallback plurals and list templates in the source language', () => {
        const fallback = messages(new Intl.Locale('de-DE'));
        assert.deepStrictEqual([fallback.items(1), fallback.items(1234), fallback.summary({ list: ['doors', 'windows', 'walls'] })], ['1 file', '1,234 files', 'doors, windows, and walls']);
    });

    it('selects the Arabic CLDR plural and formats its count in Arabic digits', () => {
        assert.strictEqual(Messages.builtin(new Intl.Locale('ar-EG')).selected(11), '١١ عنصرًا محددًا');
    });

    it('formats Persian counts in Persian digits and English counts in English digits', () => {
        assert.strictEqual(Messages.builtin(new Intl.Locale('fa-IR')).selected(123), '۱۲۳ مورد انتخاب شد');
        assert.strictEqual(Messages.builtin(new Intl.Locale('en-GB')).selected(123), '123 selected');
    });

    it.each([
        [{ Appearance: '"dark"' }, 'dark'],
        [{ Appearance: 'dark' }, 'light dark'],
        [{ Appearance: '"sepia"' }, 'light dark'],
        [{}, 'light dark'],
    ])('decodes the appearance cookie %j into the initial preference', (cookies, preference) => {
        assert.strictEqual(Appearance.initial({ cookies })[1], preference);
    });

    it.effect(
        'parameterizes atom, initial, and Root via Appearance.fromStore',
        Effect.fnUntraced(function* () {
            const custom = Appearance.fromStore(KeyValueStore.layerMemory);
            assert.strictEqual(custom.initial('dark')[1], 'dark');
            assert.strictEqual(custom.initial()[1], 'light dark');
            assert.strictEqual(Appearance.fromCookies({ cookies: { Appearance: '"dark"' } }), 'dark');
            yield* Effect.gen(function* () {
                const registry = yield* AtomRegistry.AtomRegistry;
                assert.strictEqual(registry.get(custom.atom.atom), 'dark');
                registry.set(custom.atom.atom, 'light');
                assert.strictEqual(registry.get(custom.atom.atom), 'light');
            }).pipe(Effect.provide(AtomRegistry.layerOptions({ initialValues: [custom.initial('dark')] })));
        }),
    );

    it.effect.prop(
        'round-trips Appearance.Preference cookies and falls back on arbitrary non-preference values',
        { preference: Appearance.Preference, invalid: Schema.String.check(Schema.isMaxLength(24)) },
        Effect.fnUntraced(function* ({ preference, invalid }) {
            const asserts = new TestSchema.Asserts(Appearance.Preference);
            yield* asserts.decoding().succeedEffect(preference);
            assert.strictEqual(Appearance.fromCookies({ cookies: { Appearance: encodePreferenceCookie(preference) } }), preference);
            assert.strictEqual(Appearance.fromCookies({ cookies: { Appearance: `unquoted-${invalid}` } }), 'light dark');
        }),
        { arbitrary: { seed: 2027 } },
    );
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

    it('reverses rowStart and rowEnd in RTL mode', () => {
        assert.deepStrictEqual(SpatialNavigation.move(grid, 4, { key: 'rowStart', rtl: true }), Option.some(5));
        assert.deepStrictEqual(SpatialNavigation.move(grid, 4, { key: 'rowEnd', rtl: true }), Option.some(3));
    });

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

describe('focus strip math', () => {
    const spec = FocusStrip.Layout.make({ heroWidth: 200, neighborScale: 0.8, heroGap: 16, outerGap: 8, mode: 'spatial-anchor', slots: 5 });

    it('places hero at scale 1 and neighbors at neighborScale with compositor-only offsets', () => {
        const placed = FocusStrip.place(spec, { count: 3, active: 1 });
        assert.strictEqual(placed.heroX, 0);
        assert.deepStrictEqual(
            placed.items.map(({ index, scale, active }) => ({ index, scale, active })),
            [
                { index: 0, scale: 0.8, active: false },
                { index: 1, scale: 1, active: true },
                { index: 2, scale: 0.8, active: false },
            ],
        );
        assert.deepStrictEqual(
            placed.items.map(({ x }) => x),
            [-196, 0, 196],
        );
        const rtl = FocusStrip.place(spec, { count: 3, active: 0, rtl: true });
        const ltr = FocusStrip.place(spec, { count: 3, active: 0, rtl: false });
        assert.strictEqual(rtl.heroX, -ltr.heroX);
    });

    it('computes sliding windows with accurate before and after overflow counts', () => {
        const first = FocusStrip.window({ count: 10, active: 0, slots: 5, mode: 'spatial-anchor' });
        assert.deepStrictEqual(first, { start: 0, end: 5, beforeCount: 0, afterCount: 5 });
        const stayed = FocusStrip.window({ count: 10, active: 3, slots: 5, mode: 'spatial-anchor', previous: first });
        assert.deepStrictEqual(stayed, { start: 0, end: 5, beforeCount: 0, afterCount: 5 });
        const shifted = FocusStrip.window({ count: 10, active: 6, slots: 5, mode: 'spatial-anchor', previous: stayed });
        assert.deepStrictEqual(shifted, { start: 2, end: 7, beforeCount: 2, afterCount: 3 });
        assert.deepStrictEqual(FocusStrip.Window.make(shifted), shifted);
        assert.strictEqual(FocusStrip.slotsFor({ availableWidth: 1040, heroWidth: 224, neighborScale: 0.825, padding: 24, gap: 12, bounds: { minimum: 1, maximum: 5 } }), 5);
    });

    it('selects deterministic heirs on removal, steps back, and page-jumps via step', () => {
        const previous = ['a', 'b', 'c', 'd'];
        assert.deepStrictEqual(FocusStrip.reconcile(['a', 'c', 'd'], Option.some('b'), previous), Option.some('c'));
        assert.deepStrictEqual(FocusStrip.reconcile(['a', 'b', 'c'], Option.some('d'), previous), Option.some('c'));
        assert.deepStrictEqual(FocusStrip.step(previous, { activeId: Option.some('b'), delta: -1 }), Option.some('a'));
        assert.deepStrictEqual(FocusStrip.step(previous, { activeId: Option.some('a'), delta: 2, wrap: false }), Option.some('c'));
    });

    it.effect(
        'verifies FocusStrip schema round-trips with TestSchema.Asserts',
        Effect.fnUntraced(function* () {
            yield* new TestSchema.Asserts(FocusStrip.Layout).verifyRoundTripEffect({ seed: 301, runs: 20 });
            yield* new TestSchema.Asserts(FocusStrip.Window).verifyRoundTripEffect({ seed: 302, runs: 20 });
            yield* new TestSchema.Asserts(FocusStrip.Pointer).verifyRoundTripEffect({ seed: 303, runs: 20 });
        }),
    );

    it.prop(
        'maintains window containment, overflow accounting, and RTL mirroring for any strip geometry',
        {
            count: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 20 })),
            slots: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 7 })),
            activeRatio: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 19 })),
            heroWidth: Schema.Int.check(Schema.isBetween({ minimum: 60, maximum: 320 })),
            mode: Schema.Literals(['spatial-anchor', 'center-locked']),
        },
        ({ count, slots, activeRatio, heroWidth, mode }) => {
            const active = activeRatio % count;
            const layout = FocusStrip.Layout.make({ heroWidth, neighborScale: 0.8, heroGap: 12, outerGap: 8, mode, slots });
            const range = FocusStrip.window({ count, active, slots, mode });
            assert.strictEqual(range.beforeCount, range.start);
            assert.strictEqual(range.afterCount, count - range.end);
            assert.strictEqual(range.end - range.start, Math.min(count, slots));
            assert.isAtLeast(active, range.start);
            assert.isBelow(active, range.end);
            const ltr = FocusStrip.place(layout, { count, active, window: range, rtl: false });
            const rtl = FocusStrip.place(layout, { count, active, window: range, rtl: true });
            assert.strictEqual(rtl.heroX, -ltr.heroX + 0);
            assert.strictEqual(ltr.items.filter((item) => item.active).length, 1);
        },
        { arbitrary: { seed: 2028 } },
    );
});

describe('keyboard session fsm and layout service', () => {
    const options = KeyboardSession.Options.make({ armDelay: Duration.millis(80) });

    it('commits a rapid tap before armDelay without revealing, and supports full hold-and-latch transitions', () => {
        const armed = KeyboardSession.transition(KeyboardSession.initial, KeyboardSession.Event.cases.Invoked.make({ at: 100 }), options);
        assert.strictEqual(armed.state._tag, 'Arming');
        assert.isFalse(armed.reveal);
        assert.isTrue(armed.step);
        const tapped = KeyboardSession.transition(armed.state, KeyboardSession.Event.cases.ModifierReleased.make({}), options);
        assert.deepStrictEqual(tapped.state, { _tag: 'Committed', reason: 'tap' });

        const tooEarly = KeyboardSession.transition(armed.state, KeyboardSession.Event.cases.ArmElapsed.make({ at: 150 }), options);
        assert.deepStrictEqual(tooEarly.state, armed.state);
        assert.isFalse(tooEarly.reveal);

        const held = KeyboardSession.transition(armed.state, KeyboardSession.Event.cases.ArmElapsed.make({ at: 180 }), options);
        assert.strictEqual(held.state._tag, 'Holding');
        assert.isTrue(held.reveal);

        const latched = KeyboardSession.transition(held.state, KeyboardSession.Event.cases.Typed.make({ text: 'g' }), options);
        assert.deepStrictEqual(latched.state, { _tag: 'Latched', query: 'g' });

        const releasedWhileLatched = KeyboardSession.transition(latched.state, KeyboardSession.Event.cases.ModifierReleased.make({}), options);
        assert.deepStrictEqual(releasedWhileLatched.state, { _tag: 'Latched', query: 'g' });

        const clearedQuery = KeyboardSession.transition(releasedWhileLatched.state, KeyboardSession.Event.cases.QueryChanged.make({ query: '' }), options);
        assert.deepStrictEqual(clearedQuery.state, { _tag: 'Latched', query: '' });

        const unlatched = KeyboardSession.transition(clearedQuery.state, KeyboardSession.Event.cases.Invoked.make({ at: 260 }), options);
        assert.strictEqual(unlatched.state._tag, 'Holding');
        assert.isTrue(unlatched.step);

        const escaped = KeyboardSession.transition(clearedQuery.state, KeyboardSession.Event.cases.Escaped.make({}), options);
        assert.deepStrictEqual(escaped.state, { _tag: 'Cancelled', reason: 'escape' });

        assert.isTrue(KeyboardSession.modifiersHeld({ altKey: true, ctrlKey: false, metaKey: false }));
        assert.isFalse(KeyboardSession.modifiersHeld({ altKey: false, ctrlKey: false, metaKey: false }));
        assert.isTrue(KeyboardSession.modifiersHeld({ altKey: true, ctrlKey: false, metaKey: false, shiftKey: true }, { alt: true, shift: true }));
        assert.isFalse(KeyboardSession.modifiersHeld({ altKey: true, ctrlKey: false, metaKey: false, shiftKey: false }, { alt: true, shift: true }));
        assert.isFalse(KeyboardSession.modifiersHeld({ altKey: true, ctrlKey: false, metaKey: false, shiftKey: false }, {}));
    });

    it.effect(
        'arms with Effect Clock and resolves keyboard layout maps with ASCII fallback',
        Effect.fnUntraced(function* () {
            const fiber = yield* Effect.forkChild(KeyboardSession.arm(Duration.millis(80)));
            yield* TestClock.adjust('80 millis');
            const elapsed = yield* Fiber.join(fiber);
            assert.strictEqual(elapsed._tag, 'ArmElapsed');

            const azerty = yield* Effect.flatMap(KeyboardSession.layout(new Map([['KeyQ', 'a']])), ({ character }) => Effect.all([character('KeyQ'), character('KeyZ'), character('Digit1')]));
            assert.deepStrictEqual(azerty, [Option.some('a'), Option.some('z'), Option.some('1')]);

            const fallback = yield* Effect.flatMap(KeyboardSession.layout(), ({ character }) => Effect.all([character('KeyA'), character('Digit9'), character('UnknownKey')]));
            assert.deepStrictEqual(fallback, [Option.some('a'), Option.some('9'), Option.none()]);
        }),
    );

    it.effect(
        'caches the keyboard layout and falls back when layoutchange reports no keys',
        Effect.fnUntraced(function* () {
            const target = new EventTarget();
            const refreshed = yield* Deferred.make<void>();
            const layouts = [
                () => Promise.resolve(new Map([['KeyQ', 'a']])),
                () =>
                    Promise.resolve(new Map<string, string>()).finally(() => {
                        Deferred.doneUnsafe(refreshed, Exit.void);
                    }),
            ];
            const calls = new Set<number>();
            const fakeKeyboard = Object.assign(target, {
                getLayoutMap: () => {
                    const index = calls.size;
                    calls.add(index);
                    return layouts[Math.min(index, layouts.length - 1)]?.() ?? Promise.resolve(new Map<string, string>());
                },
            });
            const { character, map } = yield* KeyboardSession.layout(fakeKeyboard);
            const first = yield* character('KeyQ');
            const second = yield* character('KeyQ');
            const countBeforeChange = calls.size;
            target.dispatchEvent(new Event('layoutchange'));
            yield* Deferred.await(refreshed);
            yield* Effect.yieldNow;
            const after = yield* character('KeyQ');
            assert.deepStrictEqual({ first, second, countBeforeChange, after }, { first: Option.some('a'), second: Option.some('a'), countBeforeChange: 1, after: Option.some('q') });
            assert.strictEqual((yield* map).get('KeyQ'), 'q');
            assert.strictEqual(calls.size, 2);
        }, Effect.scoped),
    );

    it.effect(
        'verifies KeyboardSession schema round-trips with TestSchema.Asserts',
        Effect.fnUntraced(function* () {
            yield* new TestSchema.Asserts(KeyboardSession.State).verifyRoundTripEffect({ seed: 401, runs: 20 });
            yield* new TestSchema.Asserts(KeyboardSession.Event).verifyRoundTripEffect({ seed: 402, runs: 20 });
        }),
    );

    it.prop(
        'preserves tap-commit, latch-retention, and active-cancellation invariants across arbitrary timings',
        {
            delayMs: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 400 })),
            startAt: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 10_000 })),
            text: Schema.String.check(Schema.isMinLength(1), Schema.isMaxLength(8)),
        },
        ({ delayMs, startAt, text }) => {
            const opts = KeyboardSession.Options.make({ armDelay: Duration.millis(delayMs) });
            const armed = KeyboardSession.transition(KeyboardSession.initial, KeyboardSession.Event.cases.Invoked.make({ at: startAt }), opts);
            assert.strictEqual(armed.state._tag, 'Arming');
            assert.isFalse(armed.reveal);
            assert.deepStrictEqual(KeyboardSession.transition(armed.state, KeyboardSession.Event.cases.ModifierReleased.make({}), opts).state, { _tag: 'Committed', reason: 'tap' });

            const held = KeyboardSession.transition(armed.state, KeyboardSession.Event.cases.ArmElapsed.make({ at: startAt + delayMs }), opts);
            assert.strictEqual(held.state._tag, 'Holding');
            assert.isTrue(held.reveal);

            const latched = KeyboardSession.transition(held.state, KeyboardSession.Event.cases.Typed.make({ text }), opts);
            assert.deepStrictEqual(latched.state, { _tag: 'Latched', query: text });
            assert.deepStrictEqual(KeyboardSession.transition(latched.state, KeyboardSession.Event.cases.ModifierReleased.make({}), opts).state, latched.state);
            assert.deepStrictEqual(KeyboardSession.transition(latched.state, KeyboardSession.Event.cases.Escaped.make({}), opts).state, { _tag: 'Cancelled', reason: 'escape' });
        },
        { arbitrary: { seed: 2029 } },
    );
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
