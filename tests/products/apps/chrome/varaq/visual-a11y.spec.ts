import { AxeBuilder } from '@axe-core/playwright';
import { expect, type Frame, type Page } from '@playwright/test';
import { Color } from '@rasm/color/color';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { Effect, Schema, Struct } from 'effect';
import { it } from '#/fixtures';

// --- [MODELS] --------------------------------------------------------------------------

const decodeAxeViolations = Schema.decodeUnknownSync(
    Schema.Struct({
        violations: Schema.Array(
            Schema.Struct({
                id: Schema.String,
                nodes: Schema.Array(Schema.Struct({ target: Schema.Array(Schema.Unknown) })),
            }),
        ),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseColor = (css: string) => Color.parse(css).pipe(Effect.fromResult, Effect.runSync);

const runFrameAxe = async (frame: Frame, { opaque = false }: { readonly opaque?: boolean } = {}) => {
    const runWith = async (contextArg: unknown, options: unknown) => {
        const raw: unknown = await frame.evaluate(
            ([ctx, opts]) => {
                const axe: unknown = Reflect.get(globalThis, 'axe');
                return typeof axe === 'object' && axe !== null && 'run' in axe && typeof axe.run === 'function' ? Promise.resolve(Reflect.apply(axe.run, axe, [ctx ?? document, opts])) : Promise.reject(new TypeError('axe-core was not injected into switcher frame'));
            },
            [contextArg, options] as const,
        );
        const { violations } = decodeAxeViolations(raw);
        expect(violations.map(({ id, nodes }) => ({ id, targets: nodes.map(({ target }) => target) }))).toEqual([]);
    };

    if (opaque) {
        await runWith(undefined, { runOnly: { type: 'tag', values: [...Accessibility.tags] } });
        return;
    }
    await runWith(undefined, { runOnly: { type: 'tag', values: [...Accessibility.tags] }, rules: { 'color-contrast': { enabled: false } } });
    await runWith({ exclude: [['.search-bar']] }, { runOnly: { type: 'rule', values: ['color-contrast'] } });
};

const auditOverlayAndFrame = async (page: Page, frame: Frame, { opaque = false }: { readonly opaque?: boolean } = {}) => {
    const host = await new AxeBuilder({ page })
        .setLegacyMode(true)
        .withTags([...Accessibility.tags])
        .analyze();
    expect(host.violations.map(({ id, nodes }) => ({ id, targets: nodes.map(({ target }) => target) }))).toEqual([]);
    await runFrameAxe(frame, { opaque });
};

const assertGlassBarContrast = async (frame: Frame, monolithBackgroundImage: string) => {
    const stops = [...monolithBackgroundImage.matchAll(/(?:oklch|rgb|rgba|color|lab|lch)\([^)]+\)/giu)].map((match) => parseColor(match[0]));
    expect(stops.length).toBeGreaterThanOrEqual(2);
    const barColors = await frame.evaluate(() =>
        ['.query-input', '.telemetry-host', '.telemetry-count', '.kbd-chip'].map((selector) => {
            const el = document.querySelector(selector);
            return el === null ? '' : getComputedStyle(el).color;
        }),
    );
    const backdrops = [parseColor('#000000'), parseColor('#ffffff')];
    const surfaces = stops.flatMap((stop) => backdrops.map((bg) => stop.compositeOver(bg)));
    barColors.forEach((raw) => {
        const ink = parseColor(raw);
        surfaces.forEach((surface) => {
            expect(ink.contrast(surface), `${raw} over composited glass ${surface.toCss()}`).toBeGreaterThanOrEqual(Color.levels.text.WCAG21);
        });
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

(['dark', 'light'] as const).forEach((colorScheme) =>
    it(`has zero axe violations in ${colorScheme} mode across overlay host, switcher iframe, and popup`, async ({ page, fixtures, extension, openSite, openOverlay, waitClosed, monolith }) => {
        await openSite('https://docs.example/a11y', 'Accessibility Guide');
        await page.emulateMedia({ colorScheme });
        await page.goto(fixtures.url('/'));
        await page.bringToFront();

        const panel = await openOverlay(page, 'action');
        const { backgroundImage } = await monolith(page);
        await auditOverlayAndFrame(page, panel);
        await assertGlassBarContrast(panel, backgroundImage);
        const esc = page.keyboard.down('Escape').catch(() => undefined);
        await waitClosed(page);
        await Promise.race([esc, Promise.resolve()]);
        await page.keyboard.up('Escape').catch(() => undefined);

        await page.goto('chrome://version/');
        const popup = await extension.popup(page);
        await popup.emulateMedia({ colorScheme });
        await expect(popup.locator('.monolith')).toHaveAttribute('data-ready', 'true');
        const { violations } = await new AxeBuilder({ page: popup })
            .setLegacyMode(true)
            .withTags([...Accessibility.tags])
            .analyze();
        expect(violations.map(({ id, nodes }) => ({ id, targets: nodes.map(({ target }) => target) }))).toEqual([]);
        await popup.close();
    }),
);

it('honors reduced-motion, reduced-transparency, prefers-contrast, forced-colors, and RTL without axe violations', async ({ page, fixtures, extension, openSite, openOverlay, monolith }) => {
    await openSite('https://rtl.example/ar', 'Arabic Layout Sample');
    await page.goto(fixtures.url('/'));
    await page.bringToFront();

    const panel = await openOverlay(page, 'action');
    const monolithBackdrop = () => monolith(page).then(Struct.get('backdropFilter'));
    const monolithBorder = () => monolith(page).then(Struct.get('borderStyle'));

    await page.emulateMedia({ reducedMotion: 'reduce' });
    await expect(panel.locator('.card').first()).toHaveCSS('transition-duration', '0s');

    await extension.emulateReducedTransparency(page, true);
    await expect.poll(monolithBackdrop).toBe('none');
    await expect
        .poll(() =>
            panel
                .locator('.scrim')
                .first()
                .evaluate((el) => getComputedStyle(el, '::before').backdropFilter),
        )
        .toBe('none');
    await extension.emulateReducedTransparency(page, false);

    await page.emulateMedia({ contrast: 'more' });
    await expect.poll(monolithBorder).toBe('solid');
    await expect.poll(monolithBackdrop).toBe('none');
    await auditOverlayAndFrame(page, panel, { opaque: true });

    await page.emulateMedia({ contrast: 'no-preference', forcedColors: 'active' });
    await expect.poll(monolithBorder).toBe('solid');
    await expect.poll(monolithBackdrop).toBe('none');
    await page.emulateMedia({ forcedColors: 'none' });

    await panel.evaluate(() => {
        document.documentElement.dir = 'rtl';
    });
    expect(await panel.evaluate(() => document.documentElement.matches(':dir(rtl)'))).toBe(true);
    await expect(panel.locator('.overflow-chip.prev')).toHaveCSS('direction', 'ltr');
    await auditOverlayAndFrame(page, panel);
});

(['#ffffff', '#000000'] as const).forEach((backdropHex) =>
    it(`meets WCAG 2.1 text contrast for computed scrim ink over ${backdropHex} host backdrop`, async ({ page, fixtures, openSite, openOverlay }) => {
        await openSite('https://contrast.example/', 'Contrast Target');
        await page.goto(fixtures.url(`/backdrop?color=${encodeURIComponent(backdropHex)}`));
        await page.bringToFront();

        const panel = await openOverlay(page, 'action');
        const backdropCss = await page.evaluate(() => getComputedStyle(document.body).backgroundColor);
        const tokens = await panel.evaluate(() => {
            const rootStyle = getComputedStyle(document.documentElement);
            const title = document.querySelector('.card-title');
            const meta = document.querySelector('.card-meta');
            return {
                scrimBg: rootStyle.getPropertyValue('--scrim-bg').trim(),
                titleColor: title === null ? '' : getComputedStyle(title).color,
                metaColor: meta === null ? '' : getComputedStyle(meta).color,
            };
        });

        const backdrop = parseColor(backdropCss);
        const scrim = parseColor(tokens.scrimBg).compositeOver(backdrop);
        const titleInk = parseColor(tokens.titleColor);
        const metaInk = parseColor(tokens.metaColor);

        expect(titleInk.contrast(scrim), `title ink ${tokens.titleColor} over ${tokens.scrimBg} on ${backdropHex}`).toBeGreaterThanOrEqual(Color.levels.text.WCAG21);
        expect(metaInk.contrast(scrim), `meta ink ${tokens.metaColor} over ${tokens.scrimBg} on ${backdropHex}`).toBeGreaterThanOrEqual(Color.levels.text.WCAG21);
    }),
);
