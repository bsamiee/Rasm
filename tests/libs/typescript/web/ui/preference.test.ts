import { assert, it } from '@effect/vitest';
import { AppearancePreference } from '@rasm/web-ui/appearance/preference';
import { Preference } from '@rasm/web-ui/preference';
import { AtomRegistry } from 'effect/reactivity';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    [{ Appearance: '"dark"' }, 'dark'],
    [{ Appearance: 'dark' }, 'light dark'],
    [{ Appearance: '"sepia"' }, 'light dark'],
    [{}, 'light dark'],
])('draws a request with the cookie %j in the scheme of its reader, and of the system for one it cannot read', (cookies, scheme) => {
    const request = AtomRegistry.make({ initialValues: [Preference.initial({ cookies })] });

    assert.strictEqual(request.get(AppearancePreference.preference.atom), scheme);
});
