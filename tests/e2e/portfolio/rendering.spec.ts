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

const viewers = { visitor: shown.extend<{ readonly viewed: Page }>({ viewed: ({ page }, use) => use(page) }), owner: shown.extend<{ readonly viewed: Page }>({ viewed: ({ owner }, use) => use(owner) }) };

Rendering.cases.forEach((row) =>
    viewers[row.viewer](`${row.viewer} at ${row.width}: ${row.shows}`, { tag: row.gecko === true ? '@gecko' : [] }, async ({ viewed }) => {
        await Rendering.visit(viewed, row);
        await expect.poll(() => viewed.evaluate(row.read), { timeout: 10_000 }).toStrictEqual(row.expected);
    }),
);
