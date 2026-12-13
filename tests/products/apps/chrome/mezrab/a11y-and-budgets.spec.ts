import { AxeBuilder } from '@axe-core/playwright';
import { expect, mergeTests, type Page } from '@playwright/test';
import { Color } from '@rasm/color/color';
import { Budgets } from '@rasm/testing/playwright/budgets';
import { FixtureServer } from '@rasm/testing/playwright/fixture-server';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { Effect } from 'effect';
import { it } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const REFUSED = { 'permissions-policy': 'web-share=()' } as const;
const FILL = { pseudo: null, properties: ['background-color', 'color'] } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const readColors = (element: Element, { pseudo, properties }: { readonly pseudo: string | null; readonly properties: readonly string[] }) =>
    properties.map((property) => {
        const canvas = new OffscreenCanvas(1, 1).getContext('2d');
        Object.assign(canvas ?? {}, { fillStyle: getComputedStyle(element, pseudo).getPropertyValue(property) });
        canvas?.fillRect(0, 0, 1, 1);
        return `#${Uint8Array.from(canvas?.getImageData(0, 0, 1, 1).data ?? []).toHex()}`;
    });

const assertZeroAxe = async (page: Page) => {
    const { violations } = await new AxeBuilder({ page })
        .setLegacyMode(true)
        .withTags([...Accessibility.tags])
        .analyze();
    expect(violations.map(({ id, nodes }) => ({ id, targets: nodes.map(({ target }) => target) }))).toEqual([]);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const test = mergeTests(it, FixtureServer.test);

test('has zero axe violations on visible toast in both offered and plain states', async ({ page, open, armed, extension, toast, button, settled }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await open('/a11y-offered', '<main><h1>Article</h1><p>Body copy</p></main>');
    await armed('offered');
    await extension.act(page);
    await expect(toast).toBeVisible();
    await expect(button).toBeVisible();
    await settled();
    await assertZeroAxe(page);

    await open('/a11y-plain', '<main><h1>Article</h1><p>Body copy</p></main>', REFUSED);
    await extension.act(page);
    await expect(toast).toBeVisible();
    await expect(button).toHaveCount(0);
    await settled();
    await assertZeroAxe(page);
});

test('keeps the host page layout stable when showing and hiding the toast', async ({ page, open, extension, toast, hold }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await open('/cls', '<main><h1>Layout stability</h1><p>Stable body</p></main>', REFUSED);

    await Budgets.assertStableLayout(page, async () => {
        await extension.act(page);
        await expect(toast).toBeVisible();
        await hold.seek(4000);
        await expect(page.locator('mezrab-toast')).toHaveCount(0);
    });
});

test('handles an image/svg+xml document without crashing or mounting a toast', async ({ page, fixtures, extension }) => {
    await page.goto(fixtures.url('/svg'));
    await page.bringToFront();

    await extension.act(page);

    await expect.poll(() => extension.toolbar(page)).toMatchObject({ badge: '✓' });
    await expect(page.locator('mezrab-toast')).toHaveCount(0);
});

test('matches chrome://theme/colors.css?sets=ui under browser defaults and maintains distinct WCAG-compliant light/dark fills', async ({ page, context, open, extension, toast, settled }) => {
    await page.emulateMedia({ colorScheme: null, contrast: 'no-preference' });
    const theme = await context.newPage();
    await theme.goto('chrome://theme/colors.css?sets=ui');
    const tokens = await theme.evaluate(() => {
        const sheet = new CSSStyleSheet();
        sheet.replaceSync(document.body.textContent);
        return ['--color-toast-background-prominent', '--color-toast-foreground'].map((token) => [...sheet.cssRules].flatMap((rule) => (rule instanceof CSSStyleRule ? [rule.style.getPropertyValue(token)] : [])).find((tone) => tone !== ''));
    });
    await theme.close();
    await open('/theme-default', '<main><h1>Theme</h1></main>', REFUSED);

    await extension.act(page);
    await expect(toast).toBeVisible();
    await settled();
    expect(await toast.evaluate(readColors, FILL)).toEqual(tokens);

    await page.emulateMedia({ colorScheme: 'light' });
    await settled();
    const [lightBg = '', lightFg = ''] = await toast.evaluate(readColors, FILL);

    await page.emulateMedia({ colorScheme: 'dark' });
    await settled();
    const [darkBg = '', darkFg = ''] = await toast.evaluate(readColors, FILL);

    expect([lightBg, lightFg]).not.toEqual([darkBg, darkFg]);
    const contrastOf = (fg: string, bg: string) =>
        Effect.runSync(
            Effect.gen(function* () {
                const top = yield* Effect.fromResult(Color.parse(fg));
                return top.contrast(yield* Effect.fromResult(Color.parse(bg)));
            }),
        );
    expect(contrastOf(lightFg, lightBg)).toBeGreaterThanOrEqual(Color.levels.text.WCAG21);
    expect(contrastOf(darkFg, darkBg)).toBeGreaterThanOrEqual(Color.levels.text.WCAG21);
});
