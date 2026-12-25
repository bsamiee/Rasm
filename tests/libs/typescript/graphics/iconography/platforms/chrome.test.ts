import { layerPosix } from '@effect/platform-node/NodePath';
import { assert, layer } from '@effect/vitest';
import { IconFamily } from '@rasm/iconography/family';
import { chromeIcons } from '@rasm/iconography/platforms/chrome';
import { Resvg } from '@rasm/iconography/rendering/resvg.node';
import { IconTheme } from '@rasm/iconography/rendering/theme';
import { Master } from '@rasm/iconography/source/master';
import { Array, Effect, Layer, Option, Record, Schema } from 'effect';
import { decode } from 'fast-png';

// --- [FIXTURES] ------------------------------------------------------------------------

const THEME = Schema.decodeSync(IconTheme)({ color: '#000000' });
const FULL_BLEED = Master.parse('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="currentColor"><rect width="24" height="24"/></svg>').pipe(Effect.map((master) => IconFamily.of(master)));

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.provide(Resvg.layer(), layerPosix), { excludeTestServices: true })('chromeIcons', (it) => {
    it.effect.each([
        { request: 'a path two keys share at its largest size', icons: { '16': 'icons/16.png', '48': 'icons/shared.png' }, action: { '32': 'icons/shared.png' }, widths: { 'icons/16.png': 16, 'icons/shared.png': 48 } },
        { request: 'an action path without a size at 512 pixels', icons: { '16': 'icons/16.png' }, action: 'icons/action.png', widths: { 'icons/16.png': 16, 'icons/action.png': 512 } },
    ] as const)(
        'draws $request',
        Effect.fnUntraced(function* ({ icons, action, widths }) {
            const files = yield* chromeIcons(yield* FULL_BLEED, { theme: THEME, icons, action });
            assert.deepStrictEqual(
                Record.map(files, (png) => decode(png, { checkCrc: true }).width),
                widths,
            );
        }),
    );

    it.effect(
        'pads the store icon to 96 pixels of artwork in 128',
        Effect.fnUntraced(function* () {
            const files = yield* chromeIcons(yield* FULL_BLEED, { theme: THEME, icons: { '128': 'icons/128.png' } });
            const { width, height, channels, data } = decode(Option.getOrThrow(Record.get(files, 'icons/128.png')), { checkCrc: true });
            const alpha = data.filter((_, index) => index % 4 === 3);
            assert.deepStrictEqual({ width, height, channels }, { width: 128, height: 128, channels: 4 });
            assert.deepStrictEqual(
                alpha,
                Uint8Array.from(
                    Array.makeBy(128 ** 2, (index) => {
                        const x = index % 128;
                        const y = Math.floor(index / 128);
                        return x >= 16 && x < 112 && y >= 16 && y < 112 ? 0xff : 0;
                    }),
                ),
            );
        }),
    );
});
