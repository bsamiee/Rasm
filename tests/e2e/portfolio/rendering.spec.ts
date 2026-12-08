import { expect, type Page } from '@playwright/test';
import { portfolio } from '#/fixtures';
import { Rendering } from '#/rendering';

// --- [COMPOSITION] ---------------------------------------------------------------------

const shown = portfolio.extend<object, { readonly published: void }>({
    published: [
        ({ site: { reset, publish } }, use) =>
            reset()
                .then(() => publish(Rendering.content))
                .then(use),
        { scope: 'worker', auto: true },
    ],
});

const viewers = {
    visitor: shown.extend<{ readonly viewed: Page }>({ viewed: ({ page }, use) => use(page) }),
    owner: shown.extend<{ readonly viewed: Page }>({ viewed: ({ owner }, use) => use(owner) }),
};

Rendering.cases.forEach(({ viewer, path, shows, width, read, expected }) =>
    viewers[viewer](`${viewer} at ${width}: ${shows}`, async ({ viewed }) => {
        await viewed.setViewportSize({ width, height: 900 });
        await viewed.goto(path);
        await expect.poll(() => viewed.evaluate(read), { timeout: 10_000 }).toStrictEqual(expected);
    }),
);
