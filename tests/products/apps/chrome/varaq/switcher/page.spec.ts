import { expect, type Frame, type Page } from '@playwright/test';
import { Color } from '@rasm/color/color';
import { waitForPaint } from '@rasm/testing/playwright/wait-for-paint';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Array, Number, Result, Struct } from 'effect';
import { SwitcherPage } from '#/switcher-page';

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseColor = (css: string) => Result.getOrThrow(Color.parse(css));

// --- [FIXTURES] ------------------------------------------------------------------------

const it = SwitcherPage.test;

const INK = ['.query-input', '.tab-host', '.tab-position', '.kbd-chip', '.card[aria-selected="true"] .card-title', '.card[aria-selected="true"] .card-host'];

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SESSIONS]

it('latches the panel and filters by the typed text when a printable key is pressed while the shortcut is held', async ({ page, switcher }) => {
    await switcher.openTab('https://atlas.test/', 'Atlas');
    await switcher.openTab('https://beacon.test/', 'Beacon');
    await switcher.open();
    const panel = await switcher.pressShortcut();
    await expect(panel.locator('.panel')).toHaveAttribute('data-latched', 'false');

    await page.keyboard.type('at');

    await expect(panel.locator('.panel')).toHaveAttribute('data-latched', 'true');
    await expect(panel.locator('.query-input')).toHaveValue('at');
    await expect(SwitcherPage.selected(panel)).toHaveText('Atlas');
});

it('gathers the letters typed while Alt stays down into one search, and leaves Alt to the field once it was let go', async ({ page, switcher }) => {
    await switcher.openTab('https://atlas.test/', 'Atlas');
    await switcher.openTab('https://beacon.test/', 'Beacon');
    await switcher.open();
    const panel = await switcher.pressShortcut();
    const input = panel.locator('.query-input');
    await page.keyboard.down('Alt');
    await page.keyboard.type('atl');
    await expect(input).toHaveValue('atl');
    await expect(SwitcherPage.selected(panel)).toHaveText('Atlas');
    await page.keyboard.up('Alt');

    const isPrevented = await input.evaluate((field) => !field.dispatchEvent(new KeyboardEvent('keydown', { key: 'ą', code: 'KeyA', altKey: true, bubbles: true, cancelable: true })));

    expect(isPrevented).toBe(false);
});

it('stays latched with focus on the query after the typed query is deleted', async ({ page, switcher }) => {
    await switcher.openTab('https://atlas.test/', 'Atlas');
    await switcher.open();
    const panel = await switcher.pressShortcut();
    const input = panel.getByRole('combobox');
    await page.keyboard.type('at');
    await expect(input).toHaveValue('at');
    await expect(input).toBeFocused();

    await page.keyboard.press('Backspace');
    await expect(input).toHaveValue('a');
    await page.keyboard.press('Backspace');

    await expect(input).toHaveValue('');
    await expect(input).toBeFocused();
    await expect(panel.locator('.panel')).toHaveAttribute('data-latched', 'true');
});

it('closes in one Escape and leaves the tab it opened over active', async ({ switcher }) => {
    await switcher.openTab('https://atlas.test/', 'Atlas');
    await switcher.open();
    await switcher.pressShortcut();

    await switcher.dismiss();

    expect(await switcher.activeUrl()).toBe('https://origin.test/');
});

it('returns a latched panel to held stepping on Alt+Tab and switches to the selected tab once Alt is released', async ({ page, switcher }) => {
    await switcher.openTab('https://atlas.test/', 'Atlas');
    await switcher.openTab('https://beacon.test/', 'Beacon');
    await switcher.open();
    const panel = await switcher.triggerAction();
    await expect(panel.locator('.panel')).toHaveAttribute('data-latched', 'true');

    await page.keyboard.down('Alt');
    await page.keyboard.press('Tab');
    await expect(panel.locator('.panel')).toHaveAttribute('data-latched', 'false');
    await page.keyboard.up('Alt');

    await expect(switcher.host).toHaveCount(0);
    await expect.poll(() => switcher.activeUrl()).toBe('https://atlas.test/');
});

it('switches to the tab an Alt+Tab steps to where Alt goes up before the step is drawn', async ({ switcher }) => {
    await switcher.openTab('https://atlas.test/', 'Atlas');
    await switcher.openTab('https://beacon.test/', 'Beacon');
    await switcher.open();
    const panel = await switcher.triggerAction();

    await panel.locator('.query-input').evaluate((field) => {
        field.dispatchEvent(new KeyboardEvent('keydown', { key: 'Tab', altKey: true, bubbles: true, cancelable: true }));
        field.dispatchEvent(new KeyboardEvent('keyup', { key: 'Alt', bubbles: true }));
    });

    await expect(switcher.host).toHaveCount(0);
    await expect.poll(() => switcher.activeUrl()).toBe('https://atlas.test/');
});

(
    [
        { place: 'the page', from: 8 },
        { place: 'the panel', from: 480 },
    ] as const
).forEach(({ place, from }) =>
    it(`switches to the selected tab once the pointer moves over ${place} with no modifier down, where the release never arrived`, async ({ page, switcher }) => {
        await switcher.openTab('https://atlas.test/', 'Atlas');
        await switcher.open();
        await switcher.pressShortcut();

        await page.mouse.move(from, 200);
        await page.mouse.move(from + 24, 200, { steps: 3 });

        await expect(switcher.host).toHaveCount(0);
        await expect.poll(() => switcher.activeUrl()).toBe('https://atlas.test/');
    }),
);

it('latches and filters by a typed key on a page whose Permissions-Policy refuses the keyboard map', async ({ page, switcher }) => {
    await switcher.openTab('https://safe.test/', 'Safe');
    await switcher.open({ headers: { 'permissions-policy': 'keyboard-map=()' } });
    const panel = await switcher.pressShortcut();

    await page.keyboard.type('s');

    await expect(panel.locator('.panel')).toHaveAttribute('data-latched', 'true');
    await expect(panel.locator('.query-input')).toHaveValue('s');
});

// --- [TAB_ACTIONS]

(
    [
        { shortcut: 'Backspace', press: (panel: Frame) => panel.locator('.query-input').dispatchEvent('keydown', { key: 'Backspace', altKey: true }) },
        { shortcut: 'Control+W', press: (_panel: Frame, page: Page) => page.keyboard.press('Control+w') },
    ] as const
).forEach(({ shortcut, press }) =>
    it(`closes the selected tab on ${shortcut} while the shortcut is held and selects the tab after it`, async ({ page, switcher }) => {
        await switcher.openTab('https://first.test/', 'First');
        await switcher.openTab('https://second.test/', 'Second');
        await switcher.openTab('https://third.test/', 'Third');
        await switcher.open();
        const panel = await switcher.pressShortcut();
        await page.keyboard.down('Alt');

        await press(panel, page);

        await expect.poll(() => switcher.tabs('https://third.test/*')).toStrictEqual([]);
        await expect(SwitcherPage.selected(panel)).toHaveText('Second');
    }),
);

(
    [
        { shortcut: 'Control+m', action: 'mutes', read: (tabs: readonly chrome.tabs.Tab[]) => tabs.map(({ mutedInfo }) => mutedInfo?.muted), expected: [true] },
        { shortcut: 'Control+p', action: 'pins', read: (tabs: readonly chrome.tabs.Tab[]) => tabs.map(({ pinned }) => pinned), expected: [true] },
        { shortcut: 'Control+d', action: 'duplicates', read: (tabs: readonly chrome.tabs.Tab[]) => tabs.map(({ url, pendingUrl }) => pendingUrl ?? url), expected: ['https://second.test/', 'https://second.test/'] },
        { shortcut: 'Control+s', action: 'puts to sleep', read: (tabs: readonly chrome.tabs.Tab[]) => tabs.map(({ discarded }) => discarded), expected: [true] },
    ] as const
).forEach(({ shortcut, action, read, expected }) =>
    it(`${action} the selected tab on ${shortcut} while the shortcut is held`, async ({ page, switcher }) => {
        await switcher.openTab('https://first.test/', 'First');
        await switcher.openTab('https://second.test/', 'Second');
        await switcher.open();
        await switcher.pressShortcut();
        await page.keyboard.down('Alt');

        await page.keyboard.press(shortcut);

        await expect.poll(() => switcher.tabs('https://second.test/*').then<unknown>(read)).toStrictEqual(expected);
    }),
);

it('runs the action picked in the Action Sheet on the selected tab and returns focus to the query', async ({ page, switcher }) => {
    await switcher.openTab('https://second.test/', 'Second');
    await switcher.open();
    const panel = await switcher.triggerAction();
    await page.keyboard.press('ControlOrMeta+k');
    await expect(panel.locator('.action-input')).toBeFocused();

    await page.keyboard.type('pin');
    await page.keyboard.press('Enter');

    await expect.poll(() => switcher.tabs('https://second.test/*').then((tabs) => tabs.map(({ pinned }) => pinned))).toStrictEqual([true]);
    await expect(panel.locator('.action-sheet')).toBeHidden();
    await expect(panel.locator('.query-input')).toBeFocused();
});

it('mutes the tab, then opens and closes its actions, from the M and K keys of a Cyrillic keyboard', async ({ switcher }) => {
    await switcher.openTab('https://second.test/', 'Second');
    await switcher.openTab('https://third.test/', 'Third');
    await switcher.open();
    const panel = await switcher.triggerAction();
    const press = async (key: string, code: string) => {
        const field = panel.locator(':focus');
        const chord = { key, code, ctrlKey: true };
        await field.dispatchEvent('keydown', chord);
        await field.dispatchEvent('keyup', chord);
    };

    await press('ь', 'KeyM');
    await expect.poll(() => switcher.tabs('https://third.test/*').then((tabs) => tabs.map(({ mutedInfo }) => mutedInfo?.muted))).toStrictEqual([true]);
    await press('л', 'KeyK');
    await expect(panel.locator('.action-input')).toBeFocused();
    await press('л', 'KeyK');

    await expect(panel.locator('.query-input')).toBeFocused();
});

it('closes the selected tab by the key its Action Sheet names', async ({ page, switcher }) => {
    await switcher.openTab('https://second.test/', 'Second');
    await switcher.open();
    const panel = await switcher.triggerAction();
    await page.keyboard.press('ControlOrMeta+k');
    const ariaKeyShortcuts = await panel.getByRole('option', { name: 'Close tab' }).getAttribute('aria-keyshortcuts');
    await page.keyboard.press('Escape');
    await switcher.dismiss();
    await switcher.triggerAction();

    await page.keyboard.press(ariaKeyShortcuts?.split(' ')[0] ?? '');

    await expect.poll(() => switcher.tabs('https://second.test/*')).toStrictEqual([]);
});

(
    [
        { over: 'an ordinary page', headers: {}, sheet: 'copies from the Action Sheet too', copied: 'https://first.test/one', refused: 0 },
        { over: 'a page whose Permissions-Policy keeps the clipboard from every frame', headers: { 'permissions-policy': 'clipboard-write=()' }, sheet: 'names that key where the Action Sheet is refused', copied: 'https://second.test/two', refused: 1 },
    ] as const
).forEach(({ over, headers, sheet, copied, refused }) =>
    it(`copies the address of the selected tab by its key and ${sheet} over ${over}`, async ({ page, switcher }) => {
        await switcher.openTab('https://first.test/one', 'First');
        const reader = await switcher.openTab('https://second.test/two', 'Second');
        const readClipboard = () => reader.evaluate(() => navigator.clipboard.readText());
        await switcher.open({ headers });
        const panel = await switcher.triggerAction();
        await expect(SwitcherPage.selected(panel)).toHaveText('Second');

        await page.keyboard.press('ControlOrMeta+c');

        await expect.poll(readClipboard).toBe('https://second.test/two');
        await page.keyboard.press('ArrowRight');
        await expect(SwitcherPage.selected(panel)).toHaveText('First');
        await page.keyboard.press('ControlOrMeta+k');
        await expect(panel.locator('.action-input')).toBeFocused();
        await page.keyboard.type('copy');
        await page.keyboard.press('Enter');
        await expect(panel.locator('.query-input')).toBeFocused();
        await expect.poll(readClipboard).toBe(copied);
        await expect(panel.getByRole('status')).toHaveCount(refused);
    }),
);

it('copies the text selected in the query in place of the address of the tab', async ({ page, switcher }) => {
    const reader = await switcher.openTab('https://second.test/', 'Second');
    await switcher.open();
    const panel = await switcher.triggerAction();
    await panel.getByRole('combobox').fill('second');
    await page.keyboard.press('ControlOrMeta+a');

    await page.keyboard.press('ControlOrMeta+c');

    await expect.poll(() => reader.evaluate(() => navigator.clipboard.readText())).toBe('second');
});

it('switches to the third card on Ctrl+3 while the shortcut is held', async ({ page, switcher }) => {
    await switcher.openTab('https://first.test/', 'First');
    await switcher.openTab('https://second.test/', 'Second');
    await switcher.open();
    const panel = await switcher.pressShortcut();
    await page.keyboard.down('Alt');

    await panel.locator('.query-input').dispatchEvent('keydown', { key: '3', ctrlKey: true });

    await expect(switcher.host).toHaveCount(0);
    await expect.poll(() => switcher.activeUrl()).toBe('https://first.test/');
});

it('keeps the selection on a tab Chrome replaces while the panel is open', async ({ extension, switcher }) => {
    await switcher.openTab('https://kept.test/', 'Kept');
    await switcher.openTab('https://swapped.test/', 'Swapped');
    await switcher.open();
    const panel = await switcher.triggerAction();
    const selected = panel.locator('.card[aria-selected="true"]');
    const worker = await extension.startWorker();

    const removed = await worker.evaluate(() => browser.tabs.query({ url: 'https://swapped.test/*' }).then(([tab]) => browser.tabs.discard(tab?.id).then(() => tab?.id)));

    await expect(selected).toHaveAttribute('data-asleep', 'true');
    await expect(selected.locator('.card-title')).toHaveText('Swapped');
    await expect(selected).not.toHaveAttribute('id', `card-tab:${removed}`);
});

it('opens the selected tab beside the host in Split View on Alt+Enter and separates them on a second Alt+Enter', async ({ page, extension, switcher }) => {
    await switcher.openTab('https://split.test/', 'Split');
    await switcher.open();
    const panel = await switcher.triggerAction();
    const worker = await extension.startWorker();
    const split = () => worker.evaluate(() => browser.tabs.query({ url: 'https://split.test/*' }).then((tabs) => tabs.map(({ splitViewId }) => splitViewId !== browser.tabs.SPLIT_VIEW_ID_NONE)));

    await page.keyboard.press('Alt+Enter');
    await expect.poll(split).toStrictEqual([true]);
    await expect(panel.locator('.split-bridge')).toHaveCount(1);
    await page.keyboard.press('Alt+Enter');

    await expect.poll(split).toStrictEqual([false]);
});

it('restores a tab that closed with its window, chosen under /c on Enter', async ({ context, extension, switcher }) => {
    await switcher.open();
    const worker = await extension.startWorker();
    await context.route('https://closed.test/**', (route) => route.fulfill({ contentType: 'text/html', body: `<!doctype html><title>${new URL(route.request().url()).pathname.slice(1)}</title>` }));
    const windowId = await worker.evaluate(() => browser.windows.create({ url: ['https://closed.test/notes', 'https://closed.test/drafts'], focused: false }).then((created) => created?.id));
    await expect.poll(() => switcher.tabs('https://closed.test/*').then((tabs) => tabs.map(({ title }) => title))).toStrictEqual(['notes', 'drafts']);
    await worker.evaluate((id) => browser.windows.remove(id), windowId ?? -2);
    await switcher.page.bringToFront();
    const panel = await switcher.triggerAction();

    await panel.locator('.query-input').fill('/c drafts');
    await expect(SwitcherPage.selected(panel)).toHaveText('drafts');
    await switcher.page.keyboard.press('Enter');

    await expect(switcher.host).toHaveCount(0);
    await expect.poll(() => switcher.activeUrl()).toBe('https://closed.test/drafts');
});

// --- [SCOPES]

(
    [
        { scope: '/a', state: 'muted', count: 1, mark: (tabId: number) => browser.tabs.update(tabId, { muted: true }) },
        { scope: '/p', state: 'pinned', count: 1, mark: (tabId: number) => browser.tabs.update(tabId, { pinned: true }) },
        { scope: '/g', state: 'grouped', count: 1, mark: (tabId: number) => browser.tabs.group({ tabIds: [tabId] }) },
        { scope: '/dup', state: 'duplicated', count: 2, mark: (tabId: number) => browser.tabs.duplicate(tabId) },
        { scope: '/z', state: 'discarded', count: 1, mark: (tabId: number) => browser.tabs.discard(tabId) },
        { scope: '/c', state: 'closed', count: 1, mark: (tabId: number) => browser.tabs.remove(tabId) },
    ] as const
).forEach(({ scope, state, count, mark }) =>
    it(`restricts ${scope} to tabs Chrome reports ${state} when an ordinary tab matches the same text`, async ({ extension, switcher }, { testId }) => {
        const marked = `Marked ${testId}`;
        await switcher.openTab(`https://marked-${testId}.test/`, marked);
        await switcher.openTab(`https://ordinary-${testId}.test/`, `Ordinary ${testId}`);
        await switcher.open();
        const [tab] = await switcher.tabs(`https://marked-${testId}.test/*`);
        const worker = await extension.startWorker();
        await worker.evaluate<unknown, number>(mark, tab?.id ?? -1);
        await switcher.page.bringToFront();
        const panel = await switcher.triggerAction();

        await panel.locator('.query-input').fill(`${scope} ${testId}`);

        await expect(SwitcherPage.titles(panel)).toHaveText(Array.replicate(marked, count));
        await expect(SwitcherPage.selected(panel)).toHaveText(marked);
    }),
);

it('leaves out under /w a tab Chrome moved to another window', async ({ extension, switcher }) => {
    await switcher.openTab('https://marked.test/', 'Marked');
    await switcher.open();
    const [tab] = await switcher.tabs('https://marked.test/*');
    const worker = await extension.startWorker();
    await worker.evaluate((tabId) => browser.windows.create({ tabId, focused: false }), tab?.id ?? -1);
    const panel = await switcher.triggerAction();

    await panel.locator('.query-input').fill('marked');
    await expect(SwitcherPage.selected(panel)).toHaveText('Marked');

    await panel.locator('.query-input').fill('/w marked');

    await expect(panel.locator('.empty')).toBeVisible();
});

// --- [STRIP]

it('pages through cards past the visible strip from its edge counters without moving the search bar', async ({ switcher }) => {
    await switcher.openTabs(7);
    await switcher.open();
    const panel = await switcher.triggerAction();
    const previous = panel.locator('.overflow-chip.prev');
    const next = panel.locator('.overflow-chip.next');
    await expect(previous).toBeDisabled();
    await expect(next).toHaveText(/^[1-9]\d* ›$/v);
    const bar = await panel.locator('.search-bar').boundingBox();

    await next.click();

    await expect(previous).toHaveText(/^‹ [1-9]\d*$/v);
    expect(await panel.locator('.search-bar').boundingBox()).toStrictEqual(bar);
});

it('draws a card in the popup for each of 201 open tabs', async ({ page, extension }) => {
    const open = Array.makeBy(201, (id) => ({ id, index: id, windowId: 1, title: `Tab ${id}`, url: `https://tab-${id}.test/`, lastAccessed: id }));
    await page.addInitScript((tabs) => {
        Reflect.set(browser.tabs, 'query', () => Promise.resolve(tabs));
    }, open);

    await page.goto(`${extension.origin}switcher/page.html`);

    await expect(page.locator('.card')).toHaveCount(open.length);
});

(
    [
        { reducedMotion: 'no-preference', motion: 'moves its cards without laying the panel out in each frame', moves: true },
        { reducedMotion: 'reduce', motion: 'moves no card', moves: false },
    ] as const
).forEach(({ reducedMotion, motion, moves }) =>
    it(`${motion} as it steps under prefers-reduced-motion ${reducedMotion}`, async ({ page, context, switcher }) => {
        await page.emulateMedia({ reducedMotion });
        await switcher.openTab('https://one.test/', 'One');
        await switcher.openTab('https://two.test/', 'Two');
        await switcher.open();
        await expect.poll(() => switcher.previewedUrls()).toContain('https://origin.test/');
        const panel = await switcher.triggerAction();
        await expect.poll(() => panel.evaluate(() => document.getAnimations().length)).toBe(0);
        const session = await context.newCDPSession(panel);
        await session.send('Performance.enable');
        await session.send('Animation.enable');
        await session.send('Animation.setPlaybackRate', { playbackRate: 1 / 5 });
        const countLayouts = () => session.send('Performance.getMetrics').then(({ metrics }) => metrics.find(({ name }) => name === 'LayoutCount')?.value ?? Infinity);
        const countNewLayouts = async () => {
            const earlier = await countLayouts();
            await waitForPaint(panel);
            return (await countLayouts()) - earlier;
        };
        await expect.poll(countNewLayouts).toBe(0);
        const before = await countLayouts();

        await page.keyboard.press('ArrowRight');

        await expect(SwitcherPage.selected(panel)).toHaveText('One');
        const frames = await panel.evaluate(() => {
            const { promise, resolve } = Promise.withResolvers<number>();
            const next = (count: number): void => {
                requestAnimationFrame(() => {
                    (document.getAnimations().length === 0 ? resolve : next)(document.getAnimations().length === 0 ? count : count + 1);
                });
            };
            next(0);
            return promise;
        });
        const layouts = (await countLayouts()) - before;
        expect({ moves: frames > 0, laysOutPerFrame: layouts > 1 + frames / 2 }, `${layouts} layouts, one of them the step's own, over ${frames} frames in motion`).toStrictEqual({ moves, laysOutPerFrame: false });
    }),
);

// --- [ACCESSIBILITY]

(
    [
        { colorScheme: 'dark', backdrop: '#ffffff' },
        { colorScheme: 'light', backdrop: '#000000' },
    ] as const
).forEach(({ colorScheme, backdrop }) =>
    it(`keeps its text above 4.5:1 over the rendered ${colorScheme} glass over a ${backdrop} page`, async ({ page, switcher }) => {
        await switcher.openTab('https://guide.test/', 'Guide');
        await page.emulateMedia({ colorScheme });
        await switcher.open({ body: `<style>:root { background: ${backdrop} }</style>` });
        const panel = await switcher.triggerAction();
        await expect(switcher.glass().then(Struct.get('backdropFilter'))).resolves.toMatch(/\bblur\(/v);
        const surface = panel.locator('.panel');

        const regions = await surface.evaluate((root, selectors) => {
            const { left, top } = root.getBoundingClientRect();
            return selectors.flatMap((selector) =>
                [...root.querySelectorAll<HTMLElement>(selector)].map((element) => {
                    const contents = document.createRange();
                    contents.selectNodeContents(element);
                    const input = element instanceof HTMLInputElement;
                    const box = input ? element.getBoundingClientRect() : contents.getBoundingClientRect();
                    const x = Math.ceil(box.left - left);
                    const y = Math.ceil(box.top - top);
                    return { selector, ink: getComputedStyle(element, input && element.value === '' ? '::placeholder' : null).color, x, y, width: Math.floor(box.right - left) - x, height: Math.floor(box.bottom - top) - y };
                }),
            );
        }, INK);
        const screenshot = await surface.screenshot({ animations: 'disabled', scale: 'css', style: '.panel * { -webkit-text-fill-color: transparent !important; text-shadow: none !important; }' });
        const measured = await panel.evaluate(
            async ({ image, bounds }) => {
                const bitmap = await createImageBitmap(new Blob([Uint8Array.fromBase64(image)], { type: 'image/png' }));
                const context = new OffscreenCanvas(bitmap.width, bitmap.height).getContext('2d', { willReadFrequently: true });
                context?.drawImage(bitmap, 0, 0);
                bitmap.close();
                return bounds.map(({ selector, ink, x, y, width, height }) => {
                    const pixels = context?.getImageData(x, y, width, height).data;
                    const data = pixels && new Uint8Array(pixels.buffer, pixels.byteOffset, pixels.byteLength);
                    return {
                        selector,
                        ink,
                        surfaces: [
                            ...new Set(
                                data
                                    ?.keys()
                                    .filter((index) => index % 4 === 0)
                                    .map((index) => data.subarray(index, index + 3).toHex()),
                            ),
                        ],
                    };
                });
            },
            { image: screenshot.toString('base64'), bounds: regions },
        );

        expect(measured.map(({ selector }) => selector)).toStrictEqual(INK);
        measured.forEach(({ selector, ink, surfaces }) => {
            expect(surfaces, selector).not.toHaveLength(0);
            expect(
                Array.match(
                    surfaces.map((pixel) =>
                        parseColor(ink)
                            .compositeOver(parseColor(`#${pixel}`))
                            .contrast(parseColor(`#${pixel}`)),
                    ),
                    { onEmpty: () => 0, onNonEmpty: Array.min(Number.Order) },
                ),
                `${selector} ink ${ink} over its rendered surface`,
            ).toBeGreaterThanOrEqual(Color.contrastRequirements.text.WCAG21);
        });
    }),
);

(['light', 'dark'] as const).forEach((colorScheme) =>
    it(`has no WCAG 2.2 AA violation on the page under the panel, in the panel with contrast judged outside the translucent search bar, or in the toolbar popup in the ${colorScheme} color scheme`, async ({ page, switcher }) => {
        await switcher.openTab('https://guide.test/', 'Guide');
        await page.emulateMedia({ colorScheme });
        await switcher.open();
        const panel = await switcher.triggerAction();
        expect(await scanAccessibility(page.locator(':root'))).toStrictEqual([]);
        expect(await scanAccessibility(panel.locator(':root'), { rules: { 'color-contrast': { enabled: false } } })).toStrictEqual([]);
        expect(await scanAccessibility(panel.locator(':root'), { exclude: ['.search-bar'] })).toStrictEqual(await SwitcherPage.overPreviews(panel));
        await switcher.dismiss();
        await page.goto('chrome://version/');

        const popup = await switcher.openPopup();

        await popup.emulateMedia({ colorScheme });
        await expect(popup.locator('.panel')).toHaveAttribute('data-ready', 'true');
        expect(await scanAccessibility(popup.locator(':root'))).toStrictEqual([]);
    }),
);

it('has no WCAG 2.2 AA violation, contrast included, in the panel under prefers-contrast more', async ({ page, switcher }) => {
    await switcher.openTab('https://guide.test/', 'Guide');
    await switcher.open();
    const panel = await switcher.triggerAction();

    await page.emulateMedia({ contrast: 'more' });

    await expect.poll(() => switcher.glass().then(({ borderStyle }) => borderStyle)).toBe('solid');
    expect(await scanAccessibility(panel.locator(':root'))).toStrictEqual(await SwitcherPage.overPreviews(panel));
});
