import { assert, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { FontFallback } from '@rasm/typesetting/font/fallback';
import { TypeScale } from '@rasm/typesetting/type-scale';
import { Theme } from '@rasm/web-ui/theme';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import baseCss from '@rasm/web-ui/styles/base.css?inline';
import partsCss from '@rasm/web-ui/styles/parts.css?inline';

// --- [FIXTURES] ------------------------------------------------------------------------

const type = TypeScale.make({ progression: { _tag: 'Fluid', width: { min: 320, max: 1280 }, size: { min: 16, max: 20 }, ratio: { min: 1.2, max: 1.25 }, relativeTo: 'viewport-width' }, range: { negative: 1, positive: 5 }, leading: [{ size: 16, ratio: 1.5 }], tracking: [{ size: 16, em: 0 }] });

const attachTheme = Effect.fnUntraced(function* (rules: Parameters<typeof Theme.of>[0], options?: Parameters<Theme['toCss']>[0]) {
    const css = yield* Effect.fromResult(Theme.of(rules).toCss(options));
    return yield* attachElement('style', { textContent: [css, baseCss, partsCss].join('\n') });
});

const attachMarkup = (markup: string) => Effect.map(attachElement('div', { innerHTML: markup }), (root) => (part: string) => root.querySelector<HTMLElement>(`.part-${part}`) ?? root);

const readLength = (element: HTMLElement, token: string) => {
    element.style.setProperty('width', `var(${token})`);
    return Number.parseFloat(getComputedStyle(element).width);
};

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SCALES]

it.effect.each([
    { width: 280, lengths: { '--space-s': 16, '--space-3xs-l': 2, '--text-0': 16, '--text-1': 19.2 } },
    { width: 800, lengths: { '--space-s': 18, '--space-3xs-l': 41, '--text-0': 18, '--text-1': 22.1 } },
    { width: 1600, lengths: { '--space-s': 20, '--space-3xs-l': 80, '--text-0': 20, '--text-1': 25 } },
])(
    'grows lengths between the ends of a fluid theme and holds them outside, at $width pixels',
    Effect.fnUntraced(function* ({ width, lengths }) {
        yield* Effect.promise(() => page.viewport(width, 720));
        yield* attachTheme({ type, space: { ratio: 2, pairs: [[-3, 2]] } });
        const element = yield* attachElement('div');
        Object.entries(lengths).forEach(([token, expected]) => assert.approximately(readLength(element, token), expected, 0.05, token));
    }),
);

it.effect(
    'adds a density to the height of each size without falling under the least target, and scales the space of its region alone',
    Effect.fnUntraced(function* () {
        yield* attachTheme({});
        const findPart = yield* attachMarkup("<section class='part-card' data-density='compact'><button class='part-button' data-size='xs'></button><i class='part-m'></i></section><section class='part-stack'></section>");
        const readSpace = (part: string) => readLength(findPart(part), '--space-m');

        assert.deepStrictEqual([readLength(findPart('button'), '--control-size'), readLength(findPart('m'), '--control-size')], [24, 32]);
        assert.approximately(readSpace('card') / readSpace('stack'), 0.75, 0.01);
    }),
);

it.effect(
    'keeps a hidden part out of the page, whatever its part lays out',
    Effect.fnUntraced(function* () {
        yield* attachTheme({});
        const at = yield* attachMarkup("<section class='part-stack' hidden></section><section class='part-card' hidden></section><button class='part-button' hidden></button><i class='part-group'></i>");

        assert.deepStrictEqual(
            ['stack', 'card', 'button'].map((part) => getComputedStyle(at(part)).display),
            ['none', 'none', 'none'],
        );
        assert.notStrictEqual(getComputedStyle(at('group')).display, 'none');
    }),
);

// --- [PAINT]

it.effect(
    'keeps the paint of a surface off the parts inside it, and lets an option beat what a part rests in',
    Effect.fnUntraced(function* () {
        yield* attachTheme({ parts: { hero: { variant: 'glass' } } });
        const findPart = yield* attachMarkup("<section class='part-card'><p class='part-title'></p><button class='part-button' data-variant='ghost'></button></section><section class='part-hero' data-variant='panel'></section>");
        const paint = (part: string) => {
            const { backgroundColor, borderTopWidth, backdropFilter } = getComputedStyle(findPart(part));
            return { backgroundColor, borderTopWidth, backdropFilter };
        };
        const bare = { backgroundColor: 'rgba(0, 0, 0, 0)', borderTopWidth: '0px', backdropFilter: 'none' };

        assert.deepStrictEqual([paint('title'), paint('button')], [bare, bare]);
        assert.notStrictEqual(paint('card').backgroundColor, bare.backgroundColor);
        assert.deepStrictEqual(paint('hero'), paint('card'));
    }),
);

it.effect(
    'draws a dark region inside a light page, tones and shadows included',
    Effect.fnUntraced(function* () {
        yield* emulateMedia({ colorScheme: 'light' });
        yield* attachTheme({});
        const card = "<article class='part-card' data-variant='elevated' data-tone='danger'><b class='part-badge'></b></article>";
        const [light, dark] = yield* Effect.all([attachMarkup(card), attachMarkup(`<div data-scheme='dark'>${card}</div>`)]);
        const readColors = (findPart: typeof light) => [getComputedStyle(findPart('card')).backgroundColor, getComputedStyle(findPart('badge')).color];
        yield* attachElement('style', { textContent: ':root { color-scheme: dark; }' });
        const whole = readColors(light);

        assert.deepStrictEqual(readColors(dark), whole);
    }),
);

it.effect.each([
    { person: 'a person who asks for more contrast', features: { contrast: 'more' } },
    { person: 'a person whose system sets the colors', features: { forcedColors: 'active' } },
] as const)(
    'turns glass opaque for $person',
    Effect.fnUntraced(function* ({ features }) {
        yield* attachTheme({ material: { backdrops: ['black', 'white'] } });
        const findPart = yield* attachMarkup("<div class='part-card' data-variant='glass'></div><div class='part-stack' data-variant='elevated'></div>");
        const glass = getComputedStyle(findPart('card'));
        assert.match(glass.backdropFilter, /^blur\(24px\)/v);

        yield* emulateMedia(features);

        assert.deepStrictEqual([glass.backdropFilter, glass.backgroundImage, glass.backgroundColor], ['none', 'none', getComputedStyle(findPart('stack')).backgroundColor]);
    }),
);

it.effect(
    'keeps the dot of a status in sight where the system sets the colors',
    Effect.fnUntraced(function* () {
        yield* attachTheme({});
        const findPart = yield* attachMarkup("<div class='part-card' data-variant='elevated'><i class='part-badge' data-shape='dot' data-tone='danger'></i></div>");
        yield* emulateMedia({ forcedColors: 'active' });

        assert.notStrictEqual(getComputedStyle(findPart('badge')).backgroundColor, getComputedStyle(findPart('card')).backgroundColor);
    }),
);

it.effect(
    'leaves the joined letters of a Persian region together, and spaces the Latin heading beside it',
    Effect.fnUntraced(function* () {
        yield* attachTheme({});
        const [latin, persian] = yield* Effect.all([attachMarkup("<h2 class='part-display'>Plan</h2>"), attachMarkup("<div lang='fa' dir='rtl'><h2 class='part-display'>نقشه</h2></div>")]);
        const spacing = (findPart: typeof latin) => Number.parseFloat(getComputedStyle(findPart('display')).letterSpacing) || 0;

        assert.deepStrictEqual([spacing(latin) < 0, spacing(persian)], [true, 0]);
    }),
);

it.effect(
    'prints a dark region in light colors',
    Effect.fnUntraced(function* () {
        yield* attachTheme({});
        const findPart = yield* attachMarkup("<div class='part-card' data-scheme='dark'></div>");
        const region = getComputedStyle(findPart('card'));
        assert.strictEqual(region.colorScheme, 'dark');

        yield* emulateMedia({ media: 'print' });

        assert.strictEqual(region.colorScheme, 'light');
    }),
);

// --- [PLACEMENT]

it.effect.each([
    { placement: 'its own layer', layer: undefined, width: 3 },
    { placement: 'no layer', layer: null, width: 2 },
])(
    'lets the app layer override tokens only while they sit in a layer, with $placement',
    Effect.fnUntraced(function* ({ layer, width }) {
        yield* attachTheme({}, { layer });
        yield* attachElement('style', { textContent: '@layer app { :root { --focus-ring: 3px; } }' });

        assert.strictEqual(readLength(yield* attachElement('div'), '--focus-ring'), width);
    }),
);

it.effect(
    'keeps tokens, and the paint of a surface, inside a shadow tree without registering a property',
    Effect.fnUntraced(function* () {
        const root = (yield* attachElement('div')).attachShadow({ mode: 'open' });
        const sheet = new CSSStyleSheet();
        sheet.replaceSync(`${yield* Effect.fromResult(Theme.of({ focusRing: 3 }).toCss({ selector: ':host', declarations: 'unregistered' }))}\n${baseCss}`);
        root.adoptedStyleSheets = [sheet];
        root.innerHTML = "<section class='part-card'><p class='part-title'></p></section>";
        const outside = yield* attachElement('div');
        outside.style.width = 'var(--focus-ring, 7px)';
        const title = root.querySelector('p');
        assert(title !== null);
        title.style.outline = 'var(--focus-ring, 7px) solid';

        assert.deepStrictEqual([getComputedStyle(title).outlineWidth, getComputedStyle(outside).width, getComputedStyle(title).backgroundColor], ['3px', '7px', 'rgba(0, 0, 0, 0)']);
    }),
);

it.effect(
    'quotes and escapes font names so the browser reads each family back unchanged, generic families bare',
    Effect.fnUntraced(function* () {
        const style = yield* attachTheme({
            fonts: { body: { families: [String.raw`A"pec\Lab`, 'sans-serif'], fallback: FontFallback.make({ local: ['Test"Font'], sizeAdjust: 1.05, ascentOverride: 0.8, descentOverride: 0.2, lineGapOverride: 0 }) }, heading: { families: ['Heading\nFont', 'serif'] }, code: { families: ['ui-monospace', 'Mono'] } },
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
