import { assert, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { attachElement } from '@rasm/testing/web/attach-element';
import { FontFallback } from '@rasm/typography/font/fallback';
import { TypeScale } from '@rasm/typography/scale';
import { Theme } from '@rasm/web-ui/theme';
import type { CDPSession } from '@vitest/browser-playwright';
import { Array, Duration, Effect, Number, Schema } from 'effect';
import { cdp, page } from 'vitest/browser';

// --- [OPERATIONS] ----------------------------------------------------------------------

const lengthOf = (element: HTMLElement, token: string) => {
    element.style.setProperty('width', `var(${token})`);
    return globalThis.Number.parseFloat(getComputedStyle(element).width);
};

// --- [FIXTURES] ------------------------------------------------------------------------

const motion = { base: Duration.millis(200), ratio: 3, steps: 3, bounce: 0.4 };
const type = TypeScale.make({ progression: { _tag: 'Fluid', width: { min: 320, max: 1280 }, size: { min: 16, max: 20 }, ratio: { min: 1.2, max: 1.25 }, relativeTo: 'viewport-width' }, range: { negative: 0, positive: 1 }, leading: [{ size: 16, ratio: 1.5 }], tracking: [{ size: 16, em: 0 }] });

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { width: 280, lengths: { '--space-s': 16, '--space-3xs-l': 2, '--text-0': 16, '--text-1': 19.2, '--radius': 8 } },
    { width: 320, lengths: { '--space-s': 16, '--space-3xs-l': 2, '--text-0': 16, '--text-1': 19.2, '--radius': 8 } },
    { width: 800, lengths: { '--space-s': 18, '--space-3xs-l': 41, '--text-0': 18, '--text-1': 22.1, '--radius': 9 } },
    { width: 1280, lengths: { '--space-s': 20, '--space-3xs-l': 80, '--text-0': 20, '--text-1': 25, '--radius': 10 } },
    { width: 1600, lengths: { '--space-s': 20, '--space-3xs-l': 80, '--text-0': 20, '--text-1': 25, '--radius': 10 } },
])(
    'interpolates lengths between the 320 and 1280 pixel ends of a fluid theme and holds them outside, at $width pixels',
    Effect.fnUntraced(function* ({ width, lengths }) {
        yield* Effect.promise(() => page.viewport(width, 720));
        yield* attachElement('style', { textContent: yield* Effect.fromResult(Theme.make({ type, space: { ratio: 2, steps: { negative: 3, positive: 2 }, pairs: [[-3, 2]] }, radius: 0.5 }).toCss()) });
        const element = yield* attachElement('div');
        Object.entries(lengths).forEach(([token, expected]) => assert.approximately(lengthOf(element, token), expected, 0.05, token));
    }),
);

it.effect.each([
    { placement: 'its own layer', layer: undefined, radius: 3 },
    { placement: 'no layer', layer: null, radius: 16 },
])(
    'lets the app layer override tokens only while they sit in a layer, with $placement',
    Effect.fnUntraced(function* ({ layer, radius }) {
        yield* attachElement('style', { textContent: yield* Effect.fromResult(Theme.make({ type: TypeScale.make({ ...type, progression: { _tag: 'Static', size: 16, ratio: 1.25 } }), radius: 1 }).toCss({ layer })) });
        yield* attachElement('style', { textContent: '@layer app { :root { --radius: 3px; } }' });

        assert.strictEqual(lengthOf(yield* attachElement('div'), '--radius'), radius);
    }),
);

it.effect(
    'scopes tokens of its shadow stylesheet to the shadow tree',
    Effect.fnUntraced(function* () {
        const host = yield* attachElement('div');
        const root = host.attachShadow({ mode: 'open' });
        const sheet = new CSSStyleSheet();
        sheet.replaceSync(yield* Effect.fromResult(Theme.make({ focusRing: 3 }).toShadowCss()));
        root.adoptedStyleSheets = [sheet];
        const outside = yield* attachElement('div');
        outside.style.width = 'var(--focus-ring, 7px)';
        const inside = document.importNode(outside);
        root.append(inside);

        assert.deepStrictEqual([getComputedStyle(inside).width, getComputedStyle(outside).width], ['3px', '7px']);
    }),
);

it.effect(
    'spaces durations of both motion families by the theme ratio',
    Effect.fnUntraced(function* () {
        yield* attachElement('style', { textContent: yield* Effect.fromResult(Theme.make({ motion }).toCss()) });
        const element = yield* attachElement('div');
        const durations = (family: string) => {
            element.style.transitionDuration = [1, 2, 3].map((step) => `var(--duration-${family}-${step})`).join(', ');
            const [first = 0, second = 0, third = 0] = getComputedStyle(element).transitionDuration.split(', ').map(globalThis.Number.parseFloat);
            return [second / first, third / second];
        };

        [...durations('effects'), ...durations('spatial')].forEach((ratio) => assert.approximately(ratio, 3, 0.01));
    }),
);

it.effect(
    'paints glass in a different translucent color for each color scheme',
    Effect.fnUntraced(function* () {
        const decodeColor = Schema.decodeEffect(Color.FromInput);
        yield* attachElement('style', { textContent: yield* Effect.fromResult(Theme.make({ material: { backdrops: [yield* decodeColor('#000000'), yield* decodeColor('#ffffff')] } }).toCss()) });
        const element = yield* attachElement('div');
        element.style.backgroundColor = 'var(--glass-start)';
        const [light, dark] = ['light', 'dark'].map((scheme) => {
            element.style.colorScheme = scheme;
            return getComputedStyle(element).backgroundColor;
        });

        assert.notStrictEqual(light, dark);
        assert.notInclude([light, dark], 'rgba(0, 0, 0, 0)');
    }),
);

it.effect(
    'quotes and escapes font names so the browser reads each family back unchanged, generic families bare',
    Effect.fnUntraced(function* () {
        const style = yield* attachElement('style', {
            textContent: yield* Effect.fromResult(
                Theme.make({
                    fonts: {
                        body: { families: [String.raw`A"pec\Lab`, 'sans-serif'], fallback: FontFallback.make({ local: ['Test"Font'], sizeAdjust: 1.05, ascentOverride: 0.8, descentOverride: 0.2, lineGapOverride: 0 }) },
                        heading: { families: ['Heading\nFont', 'serif'] },
                        code: { families: ['ui-monospace', 'Mono'] },
                    },
                }).toCss(),
            ),
        });
        const element = yield* attachElement('div');
        const families = ['body', 'heading', 'code'].map((role) => {
            element.style.fontFamily = `var(--font-${role})`;
            return getComputedStyle(element).fontFamily;
        });
        const sources = [...(style.sheet?.cssRules ?? [])].filter((rule) => rule instanceof CSSFontFaceRule).map((rule) => rule.style.getPropertyValue('src'));

        assert.deepStrictEqual(families, [String.raw`"A\"pec\\Lab", "A\"pec\\Lab fallback", sans-serif`, String.raw`"Heading\a Font", serif`, 'ui-monospace, Mono']);
        assert.deepStrictEqual(sources, [String.raw`local("Test\"Font")`]);
    }),
);

it.effect(
    'overshoots its target on spatial motion and never on effects',
    Effect.fnUntraced(function* () {
        yield* attachElement('style', { textContent: yield* Effect.fromResult(Theme.make({ motion }).toCss()) });
        const element = yield* attachElement('div');
        const furthest = (family: string) => {
            element.style.transitionTimingFunction = `var(--ease-${family})`;
            const effect = new KeyframeEffect(element, [], { duration: 100, easing: getComputedStyle(element).transitionTimingFunction, fill: 'both' });
            const animation = new Animation(effect);
            return Array.max(
                Array.makeBy(101, (elapsed) => {
                    animation.currentTime = elapsed;
                    return effect.getComputedTiming().progress ?? 0;
                }),
                Number.Order,
            );
        };

        assert.isAbove(furthest('spatial'), 1);
        assert.strictEqual(furthest('effects'), 1);
    }),
);

it.effect(
    'stops spatial motion and no other once the reader asks for reduced motion',
    Effect.fnUntraced(function* () {
        yield* attachElement('style', { textContent: yield* Effect.fromResult(Theme.make({ motion }).toCss()) });
        const element = yield* attachElement('div');
        element.style.transitionDuration = ['spatial', 'effects'].flatMap((family) => [1, 2, 3].map((step) => `var(--duration-${family}-${step})`)).join(', ');
        const durations = () => getComputedStyle(element).transitionDuration.split(', ');
        const moving = durations();
        const session: CDPSession = cdp();
        yield* Effect.acquireRelease(
            Effect.promise(() => session.send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-reduced-motion', value: 'reduce' }] })),
            () => Effect.promise(() => session.send('Emulation.setEmulatedMedia', { features: [] })),
        );

        assert.notInclude(moving, '0s');
        assert.deepStrictEqual(durations(), [...Array.replicate('0s', 3), ...moving.slice(3)]);
    }),
);
