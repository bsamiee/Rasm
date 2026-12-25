import { assert, it } from '@effect/vitest';
import { ReservedKeys } from '@rasm/web-interaction/keyboard/reserved';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { hotkey: 'Control+W', engine: 'chromium', platform: 'windows', surface: 'tab', kept: true },
    { hotkey: 'Meta+W', engine: 'chromium', platform: 'windows', surface: 'tab', kept: false },
    { hotkey: 'Mod+W', engine: 'chromium', platform: 'mac', surface: 'tab', kept: true },
    { hotkey: 'Mod+W', engine: 'chromium', platform: 'linux', surface: 'installed', kept: false },
    { hotkey: 'Mod+W', engine: 'chromium', platform: 'windows', surface: 'fullscreen', kept: false },
    { hotkey: 'Meta+Q', engine: 'chromium', platform: 'mac', surface: 'fullscreen', kept: true },
    { hotkey: 'Meta+Q', engine: 'chromium', platform: 'mac', surface: 'locked', kept: false },
    { hotkey: 'Mod+W', engine: 'gecko', platform: 'linux', surface: 'fullscreen', kept: true },
    { hotkey: 'Mod+L', engine: 'webkit', platform: 'mac', surface: 'tab', kept: true },
    { hotkey: 'Mod+L', engine: 'chromium', platform: 'mac', surface: 'tab', kept: false },
] as const)('$engine on $platform keeps $hotkey to itself in a $surface: $kept', ({ hotkey, kept, ...place }) => {
    assert.strictEqual(ReservedKeys.has(hotkey, place), kept);
});
