import { AxeBuilder } from '@axe-core/playwright';
import { expect, type Frame, type Page } from '@playwright/test';
import { Color } from '@rasm/color/color';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { Result, Schema, Struct } from 'effect';
import { it } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INK = ['.query-input', '.telemetry-host', '.telemetry-count', '.kbd-chip', '.card[aria-selected="true"] .card-title', '.card[aria-selected="true"] .card-meta'];

// --- [MODELS] --------------------------------------------------------------------------

const decodeAxeViolations = Schema.decodeUnknownSync(Schema.Struct({ violations: Schema.Array(Schema.Struct({ id: Schema.String, nodes: Schema.Array(Schema.Struct({ target: Schema.Array(Schema.Unknown) })) })) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseColor = (css: string) => Color.parse(css).pipe(Result.getOrThrow);

const expectAccessible = ({ violations }: ReturnType<typeof decodeAxeViolations>) => expect(violations.map(({ id, nodes }) => ({ id, targets: nodes.map(({ target }) => target) }))).toStrictEqual([]);

const auditPage = (page: Page) =>
    new AxeBuilder({ page })
        .setLegacyMode()
        .withTags([...Accessibility.tags])
        .analyze()
        .then(expectAccessible);

const auditOverlayAndFrame = async (page: Page, frame: Frame, translucent: readonly (readonly string[])[] = [['.search-bar']]) => {
    await auditPage(page);
    const runWith = async (scope: unknown, checks: unknown) => {
        const raw: unknown = await frame.evaluate(
            ([context, options]) => {
                const axe: unknown = Reflect.get(globalThis, 'axe');
                return typeof axe === 'object' && axe !== null && 'run' in axe && typeof axe.run === 'function' ? Promise.resolve(Reflect.apply(axe.run, axe, [context ?? document, options])) : Promise.reject(new TypeError('axe-core was not injected into switcher frame'));
            },
            [scope, checks] as const,
        );
        expectAccessible(decodeAxeViolations(raw));
    };

    await runWith(undefined, { runOnly: { type: 'tag', values: [...Accessibility.tags] }, rules: { 'color-contrast': { enabled: false } } });
    await runWith({ exclude: translucent }, { runOnly: { type: 'rule', values: ['color-contrast'] } });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

(
    [
        { colorScheme: 'dark', backdrop: '#ffffff' },
        { colorScheme: 'light', backdrop: '#000000' },
    ] as const
).forEach(({ colorScheme, backdrop }) =>
    it(`has accessible ${colorScheme} glass over ${backdrop} and an accessible toolbar popup`, async ({ page, origins, openSite, openOverlay, openPopup, dismissOverlay, monolith }) => {
        await openSite('https://docs.example/a11y', 'Accessibility Guide');
        await page.emulateMedia({ colorScheme });
        await page.goto(origins.url('/'));
        await page.evaluate((color) => {
            document.documentElement.style.backgroundColor = color;
        }, backdrop);
        await page.bringToFront();

        const panel = await openOverlay(page, 'action');
        expect(await monolith(page).then(Struct.get('backdropFilter'))).toMatch(/\bblur\(/v);
        await auditOverlayAndFrame(page, panel);
        await it.step('checks rendered search and selected-card text contrast', async () => {
            const surface = panel.locator('.monolith');
            const bounds = await surface.evaluate((root, selectors) => {
                const { left, top } = root.getBoundingClientRect();
                return selectors.flatMap((selector) =>
                    [...root.querySelectorAll<HTMLElement>(selector)].map((element) => {
                        const range = document.createRange();
                        range.selectNodeContents(element);
                        const input = element instanceof HTMLInputElement;
                        const box = input ? element.getBoundingClientRect() : range.getBoundingClientRect();
                        const x = Math.ceil(box.left - left);
                        const y = Math.ceil(box.top - top);
                        return { selector, ink: getComputedStyle(element, input && element.value === '' ? '::placeholder' : null).color, x, y, width: Math.floor(box.right - left) - x, height: Math.floor(box.bottom - top) - y };
                    }),
                );
            }, INK);
            expect(bounds.map(Struct.get('selector'))).toStrictEqual(INK);

            const screenshot = await surface.screenshot({ animations: 'disabled', scale: 'css', style: '.monolith * { -webkit-text-fill-color: transparent !important; text-shadow: none !important; }' });
            const measured = await panel.evaluate(
                async ({ image, regions }) => {
                    const bitmap = await createImageBitmap(new Blob([Uint8Array.fromBase64(image)], { type: 'image/png' }));
                    const context = new OffscreenCanvas(bitmap.width, bitmap.height).getContext('2d');
                    context?.drawImage(bitmap, 0, 0);
                    bitmap.close();
                    return regions.map(({ selector, ink, x, y, width, height }) => {
                        const pixels = context?.getImageData(x, y, width, height).data;
                        const data = pixels && new Uint8Array(pixels.buffer, pixels.byteOffset, pixels.byteLength);
                        const colors = data
                            ?.keys()
                            .filter((index) => index % 4 === 0)
                            .map((index) => data.subarray(index, index + 3).toHex());
                        return { selector, ink, surfaces: [...new Set(colors)] };
                    });
                },
                { image: screenshot.toString('base64'), regions: bounds },
            );

            measured.forEach(({ selector, ink, surfaces }) => {
                expect(surfaces, selector).not.toHaveLength(0);
                const text = parseColor(ink);
                const least = surfaces.reduce((minimum, pixel) => {
                    const background = parseColor(`#${pixel}`);
                    return Math.min(minimum, text.compositeOver(background).contrast(background));
                }, Infinity);
                expect(least, `${selector} ink ${ink} over its rendered background`).toBeGreaterThanOrEqual(Color.levels.text.WCAG21);
            });
        });
        await dismissOverlay(page);

        await page.goto('chrome://version/');
        const popup = await openPopup(page);
        try {
            await popup.emulateMedia({ colorScheme });
            await expect(popup.locator('.monolith')).toHaveAttribute('data-ready', 'true');
            await auditPage(popup);
        } finally {
            await popup.close();
        }
    }),
);

it('honors reduced-motion, reduced-transparency, prefers-contrast, forced-colors, and RTL without axe violations', async ({ context, page, origins, openSite, openOverlay, monolith }) => {
    await openSite('https://rtl.example/ar', 'Arabic Layout Sample');
    await page.goto(origins.url('/'));
    await page.bringToFront();

    const panel = await openOverlay(page, 'action');
    const appearance = () => monolith(page).then(({ backgroundColor, backdropFilter, borderStyle }) => ({ opaque: (parseColor(backgroundColor).alpha ?? 1) === 1, backdropFilter, borderStyle }));

    await page.emulateMedia({ reducedMotion: 'reduce' });
    await expect(panel.locator('.card').first()).toHaveCSS('transition-duration', '0s');

    const sessions = await Promise.all([page, panel].map((target) => context.newCDPSession(target)));
    const emulate = (value: '' | 'reduce') => Promise.all(sessions.map((session) => session.send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-reduced-transparency', value }] })));
    await emulate('reduce');
    await expect.poll(appearance).toMatchObject({ opaque: true, backdropFilter: 'none' });
    await expect
        .poll(() =>
            panel
                .locator('.scrim')
                .first()
                .evaluate((el) => getComputedStyle(el, '::before').backdropFilter),
        )
        .toBe('none');
    await emulate('');
    await Promise.all(sessions.map((session) => session.detach()));

    await page.emulateMedia({ contrast: 'more' });
    await expect.poll(appearance).toMatchObject({ opaque: true, borderStyle: 'solid', backdropFilter: 'none' });
    await auditOverlayAndFrame(page, panel, []);

    await page.emulateMedia({ contrast: 'no-preference', forcedColors: 'active' });
    await expect.poll(appearance).toMatchObject({ opaque: true, borderStyle: 'solid', backdropFilter: 'none' });
    await page.emulateMedia({ forcedColors: 'none' });

    await panel.evaluate(() => {
        document.documentElement.dir = 'rtl';
    });
    expect(await panel.evaluate(() => document.documentElement.matches(':dir(rtl)'))).toBe(true);
    await expect(panel.locator('.overflow-chip.prev')).toHaveCSS('direction', 'ltr');
    await auditOverlayAndFrame(page, panel);
});
