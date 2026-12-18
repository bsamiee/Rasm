import { layerPosix } from '@effect/platform-node/NodePath';
import { assert, layer } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Icon } from '@rasm/iconography/icon';
import { ChromeIcons } from '@rasm/iconography/platforms/chrome';
import { ResvgRenderer } from '@rasm/iconography/rendition/renderer.node';
import { Theme } from '@rasm/iconography/rendition/theme';
import { Master } from '@rasm/iconography/source/master';
import { Array, Effect, Layer, Option, Record, Schema } from 'effect';
import { Digest } from 'effect/crypto';
import { decode } from 'fast-png';

// --- [CONSTANTS] -----------------------------------------------------------------------

const THEME = Schema.decodeSync(Theme)({ color: '#000000' });
const FULL_BLEED = Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><rect width="24" height="24"/></svg>').pipe(Effect.map((master) => Icon.of(master)));

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.merge(ResvgRenderer.layer.pipe(Layer.provideMerge(layerPosix)), Digest.layerWebCrypto), { excludeTestServices: true })('ChromeIcons', (it) => {
    it.effect.each([
        { request: 'a path two keys share at its largest size', icons: { '16': 'icons/16.png', '48': 'icons/shared.png' }, action: { '32': 'icons/shared.png' }, widths: { 'icons/16.png': 16, 'icons/shared.png': 48 } },
        { request: 'an action path without a size at 512 pixels', icons: { '16': 'icons/16.png' }, action: 'icons/action.png', widths: { 'icons/16.png': 16, 'icons/action.png': 512 } },
    ] as const)(
        'draws $request',
        Effect.fnUntraced(function* ({ icons, action, widths }) {
            const { files } = yield* ChromeIcons.build(yield* FULL_BLEED, { theme: THEME, icons, action });
            assert.deepStrictEqual(
                Record.map(files, (png) => decode(png, { checkCrc: true }).width),
                widths,
            );
        }),
    );

    it.effect(
        'pads the store icon to 96 pixels of artwork in 128',
        Effect.fnUntraced(function* () {
            const { files } = yield* ChromeIcons.build(yield* FULL_BLEED, { theme: THEME, icons: { '128': 'icons/128.png' } });
            const { width, data } = decode(Option.getOrThrow(Record.get(files, 'icons/128.png')), { checkCrc: true });
            const alpha = [...data].filter((_, index) => index % 4 === 3);
            assert.deepStrictEqual(alpha.slice(64 * width, 65 * width), [...Array.replicate(0, 16), ...Array.replicate(0xff, 96), ...Array.replicate(0, 16)]);
            assert.deepStrictEqual(
                alpha.filter((_, index) => index % width === 64),
                [...Array.replicate(0, 16), ...Array.replicate(0xff, 96), ...Array.replicate(0, 16)],
            );
        }),
    );

    it.effect(
        'refuses a size of no pixels',
        Effect.fnUntraced(function* () {
            assertInstanceOf(yield* Effect.flip(ChromeIcons.build(yield* FULL_BLEED, { theme: THEME, icons: { '0': 'icons/0.png' } })), Schema.SchemaError);
        }),
    );
});
