import { writeFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { expect, type Page } from '@playwright/test';
import { Function } from 'effect';
import { ToastPage } from '#/toast-page';

// --- [FIXTURES] ------------------------------------------------------------------------

const LEDGER = 'https://page.test/articles/ledger?sort=desc#totals';
const it = ToastPage.test.extend<{ readonly shareable: ToastPage }>({
    shareable: async ({ toast }, use) => {
        await toast.open();
        await toast.acceptShares();
        await toast.show();
        await use(toast);
    },
});

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SHARE_BUTTON]

(
    [
        {
            tab: 'an http: tab whose navigator.canShare accepts every share',
            url: 'http://page.test/plain',
            visible: true,
            install: () => {
                Object.assign(navigator, { share: () => Promise.resolve(), canShare: () => true });
            },
        },
        {
            tab: 'an https: tab whose navigator.canShare accepts only the URL and title of the tab',
            url: LEDGER,
            visible: true,
            install: () => {
                Object.assign(navigator, { share: () => Promise.resolve(), canShare: ({ url, title }: ShareData) => url === location.href && title === document.title });
            },
        },
        {
            tab: 'a tab where navigator.canShare refuses the link',
            visible: false,
            install: () => {
                Object.assign(navigator, { share: () => Promise.resolve(), canShare: () => false });
            },
        },
        {
            tab: 'a tab where navigator.share is missing',
            visible: false,
            install: () => {
                Object.assign(navigator, { canShare: () => true });
                Reflect.deleteProperty(Navigator.prototype, 'share');
            },
        },
        {
            tab: 'a tab where navigator.canShare is missing',
            visible: false,
            install: () => {
                Object.assign(navigator, { share: () => Promise.resolve() });
                Reflect.deleteProperty(Navigator.prototype, 'canShare');
            },
        },
    ] as const
).forEach(({ tab, visible, install, ...page }) =>
    it(`${visible ? 'shows' : 'omits'} the share button on ${tab}`, async ({ toast }) => {
        await toast.open(page);
        await toast.installWebShare(install);

        await toast.show();

        await (visible ? expect(toast.share).toBeVisible() : expect(toast.share).toHaveCount(0));
    }),
);

it('draws no share button on a file: tab whose navigator.canShare accepts every share', async ({ page, extension, toast }, info) => {
    const file = info.outputPath('ledger.html');
    writeFileSync(file, '<!doctype html><title>Ledger</title>');
    await extension.allowFileAccess(true);
    await page.goto(pathToFileURL(file).href);
    await toast.acceptShares();

    await toast.show();

    await expect(toast.share).toHaveCount(0);
});

// --- [SHARING]

(
    [
        { titled: 'titled Ledger', data: { url: LEDGER, title: 'Ledger' } },
        { titled: 'with no title', data: { url: LEDGER } },
    ] as const
).forEach(({ titled, data }) =>
    it(`shares ${Object.keys(data).join(' and ')} once on a click on the share button of a page ${titled}`, async ({ toast }) => {
        await toast.open({ title: '', ...data });
        await toast.acceptShares();
        await toast.show();

        await toast.share.click();

        await expect.poll(() => toast.evaluate(() => globalThis.shares.map((share) => share.data))).toStrictEqual([data]);
    }),
);

it('stays open with its hold paused while a share it started is pending, then closes once the share resolves', async ({ page, shareable }) => {
    await shareable.share.click();
    await page.mouse.move(0, 400);
    await page.getByRole('textbox', { name: 'Other' }).focus();

    await expect.poll(() => shareable.hold(([animation]) => animation?.playState)).toBe('paused');
    await shareable.settleShare(() => globalThis.shares.at(-1)?.resolve());
    await expect(shareable.surface).toBeHidden();
});

// --- [HOLD]

(
    [
        { rest: 'the pointer', enter: (_page: Page, { share }: ToastPage) => share.hover(), leave: (page: Page) => page.mouse.move(0, 400) },
        { rest: 'keyboard focus', enter: (page: Page) => page.keyboard.press('Tab'), leave: (page: Page) => page.keyboard.press('Shift+Tab') },
    ] as const
).forEach(({ rest, enter, leave }) =>
    it(`pauses its hold while ${rest} rests on the share button and runs it again after`, async ({ page, toast }) => {
        await toast.open();
        await toast.acceptShares();
        await page.getByRole('textbox', { name: 'Draft' }).focus();
        await toast.show();
        const played = () => toast.hold(([animation]) => animation?.playState);
        await expect.poll(played).toBe('running');

        await enter(page, toast);
        await expect.poll(played).toBe('paused');
        await leave(page);

        await expect.poll(played).toBe('running');
    }),
);

it('runs its hold on under the hover a tap leaves on a screen with no hovering pointer', async ({ page, context, toast }) => {
    await toast.open();
    await toast.acceptShares();
    const session = await context.newCDPSession(page);
    await session.send('Emulation.setTouchEmulationEnabled', { enabled: true });
    await toast.show();

    await toast.share.hover();

    expect(await toast.surface.evaluate((element) => [matchMedia('(hover: none)').matches, element.matches(':hover')])).toStrictEqual([true, true]);
    expect(await toast.hold(([animation]) => animation?.playState)).toBe('running');
});

it('keeps one toast and restarts its hold when a second action finds it partway through the hold', async ({ page, extension, toast }) => {
    await toast.open();
    await toast.show();
    await toast.hold(([animation]) => {
        animation?.pause();
        Object.assign(animation ?? {}, { currentTime: 1000 });
    });

    await extension.act(page);

    await expect.poll(() => toast.hold((animations) => animations.map(({ currentTime }) => currentTime))).toStrictEqual([0]);
    await expect(toast.host).toHaveCount(1);
});

// --- [KEYBOARD]

it('leaves the toast open and Escape to the page while focus rests outside the toast', async ({ page, toast }) => {
    await toast.open({ body: '<input aria-label="Draft" onkeydown="document.body.dataset.key = event.key">' });
    await toast.acceptShares();
    await toast.show();

    await page.getByRole('textbox', { name: 'Draft' }).press('Escape');

    await expect(page.locator('body')).toHaveAttribute('data-key', 'Escape');
    expect(await toast.surface.evaluate((element) => element.matches(':popover-open'))).toBe(true);
});

(
    [
        { dismissal: 'Escape', dismiss: (page: Page) => page.keyboard.press('Escape') },
        { dismissal: 'Enter and a resolved share', dismiss: (page: Page, toast: ToastPage) => page.keyboard.press('Enter').then(() => toast.settleShare(() => globalThis.shares.at(-1)?.resolve())) },
        { dismissal: 'Enter and a canceled share', dismiss: (page: Page, toast: ToastPage) => page.keyboard.press('Enter').then(() => toast.settleShare(() => globalThis.shares.at(-1)?.reject(new DOMException('Share canceled', 'AbortError')))) },
    ] as const
).forEach(({ dismissal, dismiss }) =>
    it(`closes and returns focus to the field focused before the share button on ${dismissal}`, async ({ page, shareable }) => {
        await page.getByRole('textbox', { name: 'Draft' }).focus();
        await page.keyboard.press('Tab');
        await expect(shareable.share).toBeFocused();

        await dismiss(page, shareable);

        await expect(shareable.surface).toBeHidden();
        await expect(page.getByRole('textbox', { name: 'Draft' })).toBeFocused();
    }),
);

it('leaves focus on the page itself when focus reached the share button from outside the page and Escape closes the toast', async ({ page, shareable }) => {
    await shareable.share.focus();

    await page.keyboard.press('Escape');

    await expect(shareable.surface).toBeHidden();
    expect(await page.evaluate(() => document.activeElement === document.body)).toBe(true);
});

it('leaves focus where it is when its hold ends after focus moved from the share button to another field', async ({ page, shareable }) => {
    await page.getByRole('textbox', { name: 'Draft' }).focus();
    await page.keyboard.press('Tab');
    await expect(shareable.share).toBeFocused();
    await page.getByRole('textbox', { name: 'Other' }).click();

    await shareable.hold(([animation]) => animation?.finish());

    await expect(shareable.surface).toBeHidden();
    await expect(page.getByRole('textbox', { name: 'Other' })).toBeFocused();
});

// --- [ACCESSIBILITY]

it('announces its text to screen readers on each action', async ({ page, extension, toast }) => {
    await toast.open({ body: '<ul></ul>' });
    await toast.show();
    const text = await extension.worker.evaluate(() => browser.i18n.getMessage('copied'));
    await toast.evaluate(() => {
        [Document.prototype, Element.prototype].forEach((prototype) => {
            Object.assign(prototype, { ariaNotify: (announcement: string) => document.querySelector('ul')?.append(Object.assign(document.createElement('li'), { textContent: announcement })) });
        });
    });

    await extension.act(page);
    await expect(page.getByRole('listitem')).toHaveText([text]);
    await extension.act(page);

    await expect(page.getByRole('listitem')).toHaveText([text, text]);
});

// --- [PAGE]

it('shows on a page that painted and still parses behind a script that has not loaded', async ({ page, context, toast }) => {
    await context.route('https://page.test/held.js', Function.constVoid);
    await context.route('https://page.test/loading', (route) => route.fulfill({ contentType: 'text/html', body: `<!doctype html><title>Loading</title><p>${'Painted '.repeat(30)}</p><script src="/held.js"></script>` }));
    await page.goto('https://page.test/loading', { waitUntil: 'commit' });
    await page.waitForFunction(() => performance.getEntriesByName('first-contentful-paint').length === 1);

    await toast.show();

    expect(await page.evaluate(() => document.readyState)).toBe('loading');
});
