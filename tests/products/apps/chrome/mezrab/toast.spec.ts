import { expect } from '@playwright/test';
import { Color } from '@rasm/color/color';
import { layoutShift } from '@rasm/testing/playwright/layout-shift';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Formatter, Result } from 'effect';
import { ToastPage } from '#/toast-page';

// --- [OPERATIONS] ----------------------------------------------------------------------

const parsed = (css: string) => Result.getOrThrow(Color.parse(css));

const paint = (element: Element) => [getComputedStyle(element).backgroundColor, getComputedStyle(element).color] as const;

const deviceSize = (element: Element) => [element.getBoundingClientRect().width, element.getBoundingClientRect().height].map((length) => Math.round(length * devicePixelRatio));

// --- [FIXTURES] ------------------------------------------------------------------------

const it = ToastPage.test.extend<{ readonly setMinimumFontSize: (pixels: unknown) => Promise<void> }>({
    setMinimumFontSize: async ({ context, page }, use) => {
        const settings = await context.newPage();
        await settings.goto('chrome://settings');
        const held: unknown = await settings.evaluate("new Promise((resolve) => chrome.settingsPrivate.getPref('webkit.webprefs.minimum_font_size', ({ value }) => resolve(value)))");
        const set = async (pixels: unknown) => {
            await settings.evaluate(`new Promise((resolve) => chrome.settingsPrivate.setPref('webkit.webprefs.minimum_font_size', ${Formatter.formatJson(pixels)}, '', resolve))`);
            await page.bringToFront();
        };
        await use(set);
        await set(held);
    },
});

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SIZE]

it('keeps its on-screen size when page zoom is 200% as the action runs and when zoom returns to 100% while it shows', async ({ page, extension, toast }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await toast.open();
    const scale = await page.evaluate(() => devicePixelRatio);
    const zoom = (factor: number) =>
        extension.worker
            .evaluate(async (zoomFactor) => {
                const [tab] = await browser.tabs.query({ active: true, lastFocusedWindow: true });
                await browser.tabs.setZoomSettings(tab?.id, { scope: 'per-tab' });
                await browser.tabs.setZoom(tab?.id, zoomFactor);
            }, factor)
            .then(() => expect.poll(() => page.evaluate(() => devicePixelRatio)).toBeCloseTo(scale * factor));
    await zoom(2);
    await toast.show();
    await toast.hold(([animation]) => animation?.pause());
    const zoomed = await toast.surface.evaluate(deviceSize);
    expect(zoomed[0]).toBeGreaterThan(0);
    expect(zoomed[1]).toBeGreaterThan(0);

    await zoom(1);

    await expect.poll(() => toast.surface.evaluate(deviceSize)).toStrictEqual(zoomed);
});

it("draws the pill of a plain page on a page whose CSS unsets every element, sets every font to 5px, and hides and uppercases the root, under Chrome's 40px font size setting", async ({ page, context, toast }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    const drawn = () =>
        toast.surface.evaluate((element) => {
            const { font, visibility, opacity } = getComputedStyle(element);
            const { width, height } = element.getBoundingClientRect();
            return { font, visibility, opacity, width, height, text: element instanceof HTMLElement && element.textContent };
        });
    await toast.open();
    await toast.show();
    const plain = await drawn();
    await toast.open({ body: '<style>* { all: unset !important; font-size: 5px !important } :root { visibility: hidden !important; text-transform: uppercase !important }</style><p>Hostile</p>' });
    const session = await context.newCDPSession(page);
    await session.send('Page.setFontSizes', { fontSizes: { standard: 40 } });

    await toast.show();

    expect(await drawn()).toStrictEqual(plain);
});

it("raises its type to Chrome's 24px minimum font size and keeps its text inside the pill", async ({ page, toast, setMinimumFontSize }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await setMinimumFontSize(24);
    await toast.open();

    await toast.show();

    await expect(toast.surface).toHaveCSS('font-size', '24px');
    const overflow = await toast.surface.evaluate((element) => {
        const pill = element.getBoundingClientRect();
        const contents = document.createRange();
        contents.selectNodeContents(element);
        const text = contents.getBoundingClientRect();
        return Math.max(pill.top - text.top, text.bottom - pill.bottom, pill.left - text.left, text.right - pill.right);
    });
    expect(overflow, 'text length outside the pill').toBeLessThanOrEqual(0);
});

it('centers its pill in a viewport too narrow for it, with a whole share button of at least 24 by 24px inside the pill', async ({ page, toast }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await page.setViewportSize({ width: 120, height: 400 });
    await toast.open();
    await toast.acceptShares();

    await toast.show();

    expect(await toast.surface.locator('span').evaluate(({ scrollWidth, clientWidth }) => scrollWidth - clientWidth), 'text length the narrow pill cuts').toBeGreaterThan(0);
    const { left, right } = await toast.surface.evaluate((element) => ({ left: element.getBoundingClientRect().left, right: innerWidth - element.getBoundingClientRect().right }));
    expect(left, 'gap before the pill').toBeGreaterThan(0);
    expect(right, 'gap after the pill').toBe(left);
    await expect(toast.share).toBeInViewport({ ratio: 1 });
    expect(await toast.share.evaluate((element) => Math.min(element.getBoundingClientRect().width, element.getBoundingClientRect().height))).toBeGreaterThanOrEqual(24);
});

// --- [PAINT]

it("paints the toast background and foreground of chrome://theme in the browser's own color scheme", async ({ page, context, toast }) => {
    await page.emulateMedia({ colorScheme: null, contrast: 'no-preference' });
    const theme = await context.newPage();
    await theme.goto('chrome://theme/colors.css?sets=ui');
    const tokens = await theme.evaluate(() => {
        const sheet = new CSSStyleSheet();
        sheet.replaceSync(document.body.textContent);
        return ['--color-toast-background-prominent', '--color-toast-foreground'].map((token) => [...sheet.cssRules].flatMap((rule) => (rule instanceof CSSStyleRule ? [rule.style.getPropertyValue(token)] : [])).find((tone) => tone !== '') ?? '');
    });
    await theme.close();
    await toast.open();

    await toast.show();

    await toast.settled();
    const painted = await toast.surface.evaluate(paint);
    expect(painted.map((css) => parsed(css).toHex())).toStrictEqual(tokens.map((css) => parsed(css).toHex()));
});

(['light', 'dark'] as const).forEach((colorScheme) =>
    it(`keeps its text above 4.5:1 and the share button's keyboard focus ring above 3:1 against its opaque fill in the ${colorScheme} color scheme`, async ({ page, toast }) => {
        await page.emulateMedia({ colorScheme, reducedMotion: 'reduce' });
        await toast.open();
        await toast.acceptShares();
        await toast.show();
        await page.getByRole('textbox', { name: 'Draft' }).focus();

        await page.keyboard.press('Tab');

        await expect(toast.share).toBeFocused();
        await expect(toast.share).toHaveCSS('outline-style', 'solid', { pseudo: 'before' });
        const [fill, text] = await toast.surface.evaluate(paint);
        const ring = await toast.share.evaluate((element) => getComputedStyle(element, '::before').outlineColor);
        expect(parsed(fill).alpha).toBe(1);
        expect(parsed(text).contrast(parsed(fill)), `text ${text} on fill ${fill}`).toBeGreaterThanOrEqual(Color.levels.text.WCAG21);
        expect(parsed(ring).contrast(parsed(fill)), `ring ${ring} on fill ${fill}`).toBeGreaterThanOrEqual(Color.levels.ui.WCAG21);
    }),
);

it('paints in an Incognito window under a light color scheme the fill and text it paints under a dark one', async ({ page, context, extension, toast }) => {
    await page.emulateMedia({ colorScheme: 'light' });
    await toast.open();
    await toast.show();
    await toast.settled();
    const light = await toast.surface.evaluate(paint);
    await page.emulateMedia({ colorScheme: 'dark' });
    await toast.settled();
    const dark = await toast.surface.evaluate(paint);
    expect(dark, 'dark tones that differ from the light ones').not.toStrictEqual(light);
    const worker = await extension.reload({ enableInIncognito: true });
    const [tab] = await Promise.all([context.waitForEvent('page'), worker.evaluate(() => browser.windows.create({ incognito: true, url: 'about:blank' }))]);
    await tab.emulateMedia({ colorScheme: 'light' });
    const incognito = new ToastPage(tab, extension);
    await incognito.open({ url: 'https://private.test/' });

    await incognito.show();

    await incognito.settled();
    expect(await incognito.surface.evaluate(paint)).toStrictEqual(dark);
});

it('paints the CanvasText system color under Canvas text under prefers-contrast more', async ({ page, toast }) => {
    await page.emulateMedia({ contrast: 'more' });
    await toast.open({ body: '<p style="background-color: CanvasText; color: Canvas">System</p>' });
    const [fill, text] = await page.getByText('System').evaluate(paint);

    await toast.show();

    await expect(toast.surface).toHaveCSS('background-color', fill);
    await expect(toast.surface).toHaveCSS('color', text);
});

it('draws a border, its link icon in CanvasText, and its share glyph in ButtonText under forced colors, and no border without them', async ({ page, toast }) => {
    await toast.open({ body: '<p style="background-color: CanvasText">Link</p><p style="background-color: ButtonText">Share</p>' });
    await toast.acceptShares();
    await toast.show();
    await expect(toast.surface).toHaveCSS('border-block-start-style', 'none');

    await page.emulateMedia({ forcedColors: 'active' });

    const [link = '', share = ''] = await page.locator('p').evaluateAll((swatches) =>
        swatches.map((swatch) => {
            swatch.style.setProperty('forced-color-adjust', 'none');
            return getComputedStyle(swatch).backgroundColor;
        }),
    );
    await expect(toast.surface).toHaveCSS('border-block-start-style', 'solid');
    await expect(toast.surface).toHaveCSS('background-color', link, { pseudo: 'before' });
    await expect(toast.share).toHaveCSS('background-color', share, { pseudo: 'after' });
});

// --- [MOTION]

(
    [
        { reducedMotion: 'no-preference', motion: 'moves as it enters and again as it leaves', entering: true },
        { reducedMotion: 'reduce', motion: 'runs no transition as it enters or leaves', entering: false },
    ] as const
).forEach(({ reducedMotion, motion, entering }) =>
    it(`${motion} under prefers-reduced-motion ${reducedMotion}`, async ({ page, context, toast }) => {
        await page.emulateMedia({ reducedMotion });
        await toast.open();
        const session = await context.newCDPSession(page);
        const started = new Set<string>();
        session.on('Animation.animationStarted', ({ animation }) => {
            if (animation.type === 'CSSTransition') {
                started.add(animation.id);
            }
        });
        await session.send('Animation.enable');
        await toast.show();
        await toast.hold(([animation]) => animation?.pause());
        await toast.settled();
        const entered = started.size;

        await toast.hold(([animation]) => animation?.finish());

        await expect(toast.host).toHaveCount(0);
        expect({ entering: entered > 0, leaving: started.size > entered }).toStrictEqual({ entering, leaving: entering });
    }),
);

it('leaves the page when Chrome cancels its exit motion', async ({ page, context, toast }) => {
    await toast.open();
    await toast.show();
    await toast.settled();
    const session = await context.newCDPSession(page);
    await session.send('Animation.setPlaybackRate', { playbackRate: 1 / 20 });
    await toast.hold(([animation]) => animation?.finish());
    await expect.poll(() => page.locator('mezrab-toast output:not(:popover-open)').evaluateAll((closing) => closing.flatMap((element) => element.getAnimations()).map(({ playState }) => playState))).toContain('running');

    await page.emulateMedia({ reducedMotion: 'reduce' });

    await expect(toast.host).toHaveCount(0, { timeout: 1000 });
});

// --- [PAGE]

it('passes a click on its pill to the page beneath', async ({ page, toast }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await toast.open({ body: '<button style="position: fixed; inset: 0 0 auto; block-size: 96px" onclick="this.ariaPressed = true">Under</button>' });
    await toast.show();
    const center = await toast.surface.evaluate((element) => [element.getBoundingClientRect().left + element.getBoundingClientRect().width / 2, element.getBoundingClientRect().top + element.getBoundingClientRect().height / 2] as const);

    await page.mouse.click(...center);

    await expect(page.getByRole('button', { name: 'Under', pressed: true })).toBeVisible();
});

it('shifts no page content as it shows and leaves', async ({ page, toast }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await toast.open({ body: '<main><h1>Article</h1><p>Body copy</p></main>' });

    const shift = await layoutShift(page, async () => {
        await toast.show();
        await toast.hold(([animation]) => animation?.finish());
        await expect(toast.host).toHaveCount(0);
    });

    expect(shift).toBe(0);
});

// --- [ACCESSIBILITY]

it('has no WCAG 2.2 AA violation while it shows a share button', async ({ page, toast }) => {
    await toast.open();
    await toast.acceptShares();
    await toast.show();
    await toast.hold(([animation]) => animation?.pause());

    expect(await scanAccessibility(page.locator(':root'))).toStrictEqual([]);

    await expect(toast.share).toBeVisible();
});
