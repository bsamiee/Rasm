import { fileURLToPath } from 'node:url';
import { expect, type Page, test } from '@playwright/test';
import { Array } from 'effect';
import stylelint from 'stylelint';

// --- [VALUES] --------------------------------------------------------------------------

const CONFIG = fileURLToPath(new URL('../../../.config/stylelint.config.ts', import.meta.url));

// --- [OPERATIONS] ----------------------------------------------------------------------

const computedStyles = (page: Page, css: string) =>
    page.evaluate((text) => {
        const sheet = new CSSStyleSheet();
        sheet.replaceSync(text);
        document.adoptedStyleSheets = [sheet];
        return [...document.querySelectorAll('div')].map((element) => {
            const style = getComputedStyle(element);
            return [...style].map((name) => `${name}: ${style.getPropertyValue(name)}`).join('; ');
        });
    }, css);

// --- [FIXTURES] ------------------------------------------------------------------------

const DECLARATIONS = [
    'overflow: clip',
    'overflow-inline: visible',
    'overflow-block: scroll !important',
    'border: 1px solid',
    'border-image: linear-gradient(currentcolor, transparent) 1',
    'border-block: 2px dashed',
    'border-inline-start-width: 4px',
    'margin: 1px',
    'margin-inline: 2px',
    'margin-inline-start: 3px !important',
    'inline-size: 10px',
    'width: 20px',
    'max-block-size: 30px',
    'max-height: 40px',
    'font: 1rem serif',
    'font-synthesis-position: none',
    'line-height: 2',
    'word-wrap: break-word',
    'overflow-wrap: anywhere',
    'transition: rotate 1s',
    'transition-behavior: allow-discrete',
    'opacity: 0.5',
    'position: relative',
    'all: unset',
    '&:not(p) { opacity: 1; overflow: auto; }',
    '@media (width > 1px) { opacity: 0.25; margin: 5px; }',
];

// --- [TESTS] ---------------------------------------------------------------------------

test('each longhand a later shorthand resets in Chromium has one report', async ({ page }) => {
    const pairs = await page.evaluate(() => {
        const { style } = document.createElement('div');
        const reset = (name: string): readonly string[] => {
            style.cssText = `${name}: unset`;
            return [...style];
        };
        return Object.keys(style)
            .map((name) => name.replaceAll(/[A-Z]/gv, (letter) => `-${letter.toLowerCase()}`))
            .filter((name) => name !== 'all' && !name.startsWith('webkit'))
            .flatMap((shorthand) => {
                const longhands = reset(shorthand).filter((name) => !name.startsWith('-'));
                return longhands.length > 1 ? longhands.map((longhand) => ({ shorthand, longhand })) : [];
            });
    });
    const code = pairs.map(({ shorthand, longhand }) => `.a { ${longhand}: initial; ${shorthand}: initial; }`).join('\n');
    const { results } = await stylelint.lint({ code, configFile: CONFIG });
    const reports = Map.groupBy(
        results.flatMap(({ warnings }) => warnings).filter(({ rule }) => rule === 'taraz/no-overridden-declarations' || rule === 'declaration-block-no-shorthand-property-overrides'),
        ({ line }) => line,
    );

    expect(pairs.length).toBeGreaterThan(300);
    expect(pairs.filter((_, index) => reports.get(index + 1)?.length !== 1)).toStrictEqual([]);
});

test('fixes of the workspace configuration keep every computed style', async ({ page }) => {
    const blocks = Array.cartesian(DECLARATIONS, DECLARATIONS).map(
        ([first, last], index) =>
            `.b${index} { ${Array.dedupe([first, DECLARATIONS[(index * 7) % DECLARATIONS.length], last])
                .join('; ')
                .replaceAll('};', '}')}; }`,
    );
    const before = `@layer a { ${blocks.join('\n')} }`;
    const { code = '' } = await stylelint.lint({ code: before, configFile: CONFIG, fix: true });
    await page.setContent(blocks.map((_, index) => `<div class="b${index}"></div>`).join(''));
    const written = await computedStyles(page, before);
    const fixed = await computedStyles(page, code);

    expect(code).not.toBe(before);
    expect(blocks.filter((_, index) => written[index] !== fixed[index])).toStrictEqual([]);
});
