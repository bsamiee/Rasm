import { it } from '@effect/vitest';
import { DisplayShortcut } from '@rasm/web-ui/display/shortcut';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { HtmlScene } from 'effect/ui/html/testing';
import { Locator } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const chords = { find: 'Mod+Shift+K', layers: ['G', 'L'], redo: { default: 'Mod+Y', mac: 'Mod+Shift+Z' } } as const;

const Keys = Html.component({ name: 'Keys', props: Schema.Struct({ chord: Schema.Literals(['find', 'layers', 'redo']), platform: Schema.Literals(['mac', 'windows', 'linux']) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.p.children(DisplayShortcut(h, { keys: chords[h.props.chord], platform: h.props.platform })),
});

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { chord: 'find', platform: 'mac', keyText: '⇧ ⌘ K', spokenText: 'Shift Command K' },
    { chord: 'find', platform: 'windows', keyText: 'Ctrl+Shift+K', spokenText: 'Control Shift K' },
    { chord: 'layers', platform: 'linux', keyText: 'G L', spokenText: 'G, L' },
    { chord: 'redo', platform: 'mac', keyText: '⇧ ⌘ Z', spokenText: 'Shift Command Z' },
] as const)('draws $drawn left to right and says "$spoken" on $platform', ({ chord, platform, keyText, spokenText }) => {
    const scene = HtmlScene.start(Keys, { chord, platform });
    scene.expect(Locator.attr('dir', 'ltr')).toHaveText(keyText);
    scene.expect(Locator.attr('data-visually-hidden')).toHaveText(spokenText);
});
