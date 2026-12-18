import { assert, it } from '@effect/vitest';
import { Appearance } from '@rasm/web-ui/appearance';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    [{ Appearance: '"dark"' }, 'dark'],
    [{ Appearance: 'dark' }, 'light dark'],
    [{ Appearance: '"sepia"' }, 'light dark'],
    [{}, 'light dark'],
])('decodes the appearance cookie %j into the initial preference', (cookies, preference) => {
    assert.strictEqual(Appearance.initial({ cookies })[1], preference);
});
