import { expect } from '@playwright/test';
import { Color } from '@rasm/color/color';
import { layoutShift } from '@rasm/testing/playwright/layout-shift';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Formatter, Result } from 'effect';
import { ToastPage } from '#/toast-page';

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseColor = (css: string) => Result.getOrThrow(Color.parse(css));

const readColors = (element: Element) => [getComputedStyle(element).backgroundColor, getComputedStyle(element).color] as const;

const deviceSize = (element: Element) => [element.getBoundingClientRect().width, element.getBoundingClientRect().height].map((length) => Math.round(length * devicePixelRatio));

// --- [FIXTURES] ------------------------------------------------------------------------

const it = ToastPage.test.extend<{ readonly setMinimumFontSize: (pixels: unknown) => Promise<void> }>({
    setMinimumFontSize: async ({ context, page }, use) => {
        const settings = await context.newPage();
        await settings.goto('chrome://settings');
        const previous: unknown = await settings.evaluate("new Promise((resolve) => chrome.settingsPrivate.getPref('webkit.webprefs.minimum_font_size', ({ value }) => resolve(value)))");
        const set = async (pixels: unknown) => {
            await settings.evaluate(`new Promise((resolve) => chrome.settingsPrivate.setPref('webkit.webprefs.minimum_font_size', ${Formatter.formatJson(pixels)}, '', resolve))`);
            await page.bringToFront();
        };
        await use(set);
        await set(previous);
    },
});

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SIZE]

it('keeps its on-screen size when page zoom is 200% as the action runs and when zoom returns to 100% while it shows', async ({ page, extension, toast }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await toast.open();
    const scale = await page.evaluate(() => devicePixelRatio);
    const zoom = (factor: number) =>
        extension
            .startWorker()
            .then((worker) =>
                worker.evaluate(async (zoomFactor) => {
                    const [tab] = await browser.tabs.query({ active: true, lastFocusedWindow: true });
                    await browser.tabs.setZoomSettings(tab?.id, { scope: 'per-tab' });
                    await browser.tabs.setZoom(tab?.id, zoomFactor);
                }, factor),
            )
            .then(() => expect.poll(() => page.evaluate(() => devicePixelRatio)).toBeCloseTo(scale * factor));
    await zoom(2);
    await toast.show();
    await toast.timeout(([animation]) => animation?.pause());
    const zoomed = await toast.popover.evaluate(deviceSize);
    expect(zoomed[0]).toBeGreaterThan(0);
    expect(zoomed[1]).toBeGreaterThan(0);

    await zoom(1);

    await expect.poll(() => toast.popover.evaluate(deviceSize)).toStrictEqual(zoomed);
});

it("draws the pill of a plain page on a page whose CSS unsets every element, sets every font to 5px, and hides and uppercases the root, under Chrome's 40px font size setting", async ({ page, context, toast }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    const readAppearance = () =>
        toast.popover.evaluate((element) => {
            const { font, visibility, opacity } = getComputedStyle(element);
            const { width, height } = element.getBoundingClientRect();
            return { font, visibility, opacity, width, height, text: element instanceof HTMLElement && element.textContent };
        });
    await toast.open();
    await toast.show();
    const plain = await readAppearance();
    await toast.open({ body: '<style>* { all: unset !important; font-size: 5px !important } :root { visibility: hidden !important; text-transform: uppercase !important }</style><p>Hostile</p>' });
    const session = await context.newCDPSession(page);
    await session.send('Page.setFontSizes', { fontSizes: { standard: 40 } });

    await toast.show();

    expect(await readAppearance()).toStrictEqual(plain);
});

it("raises its type to Chrome's 24px minimum font size and keeps its text inside the pill", async ({ page, toast, setMinimumFontSize }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await setMinimumFontSize(24);
    await toast.open();

    await toast.show();

    await expect(toast.popover).toHaveCSS('font-size', '24px');
    const overflow = await toast.popover.evaluate((element) => {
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

    expect(await toast.popover.locator('span').evaluate(({ scrollWidth, clientWidth }) => scrollWidth - clientWidth), 'text length the narrow pill cuts').toBeGreaterThan(0);
    const { left, right } = await toast.popover.evaluate((element) => ({ left: element.getBoundingClientRect().left, right: innerWidth - element.getBoundingClientRect().right }));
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

    await toast.waitForTransitions();
    const painted = await toast.popover.evaluate(readColors);
    expect(painted.map((css) => parseColor(css).toHex())).toStrictEqual(tokens.map((css) => parseColor(css).toHex()));
});

(
    [
        { media: { colorScheme: 'light' }, text: Color.levels.text, border: 'none' },
        { media: { colorScheme: 'dark' }, text: Color.levels.text, border: 'none' },
        { media: { contrast: 'more' }, text: Color.levels.body, border: 'none' },
        { media: { forcedColors: 'active' }, text: Color.levels.text, border: 'solid' },
    ] as const
).forEach(({ media, text, border }) =>
    it(`keeps its text above ${text.WCAG21}:1 and its icons and keyboard focus ring above ${Color.levels.ui.WCAG21}:1 on an opaque fill with border ${border} under ${Formatter.formatJson(media)}`, async ({ page, toast }) => {
        await page.emulateMedia({ ...media, reducedMotion: 'reduce' });
        await toast.open();
        await toast.acceptShares();
        await toast.show();
        await page.getByRole('textbox', { name: 'Draft' }).focus();

        await page.keyboard.press('Tab');

        await expect(toast.share).toBeFocused();
        await expect(toast.share).toHaveCSS('outline-style', 'solid', { pseudo: 'before' });
        await expect(toast.popover).toHaveCSS('border-block-start-style', border);
        const [background, foreground] = await toast.popover.evaluate(readColors);
        const marks = await toast.popover.evaluate((surface) => {
            const button = surface.querySelector('button') ?? surface;
            return { link: getComputedStyle(surface, '::before').backgroundColor, share: getComputedStyle(button, '::after').backgroundColor, ring: getComputedStyle(button, '::before').outlineColor };
        });
        const fill = parseColor(background);
        expect(fill.alpha).toBe(1);
        expect(parseColor(foreground).contrast(fill), `text ${foreground} on fill ${background}`).toBeGreaterThanOrEqual(text.WCAG21);
        Object.entries(marks).forEach(([name, mark]) => {
            expect(parseColor(mark).contrast(fill), `${name} ${mark} on fill ${background}`).toBeGreaterThanOrEqual(Color.levels.ui.WCAG21);
        });
    }),
);

it('paints in an Incognito window under a light color scheme the fill and text it paints under a dark one', async ({ page, context, extension, toast }) => {
    await page.emulateMedia({ colorScheme: 'light' });
    await toast.open();
    await toast.show();
    await toast.waitForTransitions();
    const light = await toast.popover.evaluate(readColors);
    await page.emulateMedia({ colorScheme: 'dark' });
    await toast.waitForTransitions();
    const dark = await toast.popover.evaluate(readColors);
    expect(dark, 'dark tones that differ from the light ones').not.toStrictEqual(light);
    const worker = await extension.reload({ enableInIncognito: true });
    const [tab] = await Promise.all([context.waitForEvent('page'), worker.evaluate(() => browser.windows.create({ incognito: true, url: 'about:blank' }))]);
    await tab.emulateMedia({ colorScheme: 'light' });
    const incognito = new ToastPage(tab, extension);
    await incognito.open({ url: 'https://private.test/' });

    await incognito.show();

    await incognito.waitForTransitions();
    expect(await incognito.popover.evaluate(readColors)).toStrictEqual(dark);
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
        await toast.timeout(([animation]) => animation?.pause());
        await toast.waitForTransitions();
        const entered = started.size;

        await toast.timeout(([animation]) => animation?.finish());

        await expect(toast.host).toHaveCount(0);
        expect({ entering: entered > 0, leaving: started.size > entered }).toStrictEqual({ entering, leaving: entering });
    }),
);

it('leaves the page when Chrome cancels its exit motion', async ({ page, context, toast }) => {
    await toast.open();
    await toast.show();
    await toast.waitForTransitions();
    const session = await context.newCDPSession(page);
    await session.send('Animation.setPlaybackRate', { playbackRate: 0 });
    await toast.timeout(([animation]) => animation?.finish());
    await expect.poll(() => page.locator('mezrab-toast output:not(:popover-open)').evaluateAll((closing) => closing.flatMap((element) => element.getAnimations()).map(({ playState }) => playState))).toContain('running');

    await page.emulateMedia({ reducedMotion: 'reduce' });

    await expect(toast.host).toHaveCount(0);
});

// --- [PAGE]

it('passes a click on its pill to the page beneath', async ({ page, toast }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await toast.open({ body: '<button style="position: fixed; inset: 0 0 auto; block-size: 96px" onclick="this.ariaPressed = true">Under</button>' });
    await toast.show();
    const center = await toast.popover.evaluate((element) => [element.getBoundingClientRect().left + element.getBoundingClientRect().width / 2, element.getBoundingClientRect().top + element.getBoundingClientRect().height / 2] as const);

    await page.mouse.click(...center);

    await expect(page.getByRole('button', { name: 'Under', pressed: true })).toBeVisible();
});

it('shifts no page content as it shows and leaves', async ({ page, toast }) => {
    await page.emulateMedia({ reducedMotion: 'reduce' });
    await toast.open({ body: '<main><h1>Article</h1><p>Body copy</p></main>' });

    const shift = await layoutShift(page, async () => {
        await toast.show();
        await toast.timeout(([animation]) => animation?.finish());
        await expect(toast.host).toHaveCount(0);
    });

    expect(shift).toBe(0);
});

// --- [ACCESSIBILITY]

it('has no WCAG 2.2 AA violation while it shows a share button', async ({ page, toast }) => {
    await toast.open();
    await toast.acceptShares();
    await toast.show();
    await toast.timeout(([animation]) => animation?.pause());
    await toast.waitForTransitions();

    expect(await scanAccessibility(page.locator(':root'))).toStrictEqual([]);

    await expect(toast.share).toBeVisible();
});
