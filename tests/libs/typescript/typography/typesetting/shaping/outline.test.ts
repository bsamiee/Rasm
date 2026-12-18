import { readFileSync } from 'node:fs';
import { assert, it } from '@effect/vitest';
import { Face } from '@rasm/typography/font/face';
import { Outline } from '@rasm/typography/shaping/outline';
import { ShapedText } from '@rasm/typography/shaping/shaped-text';
import { CharacterStyle } from '@rasm/typography/style/character';
import { Point } from '@rasm/vector/primitives/point';
import { Effect, Layer, Option } from 'effect';
import { Digest } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SOURCE_SERIF_WOFF2 = readFileSync(new URL(import.meta.resolve('@fontsource-variable/source-serif-4/files/source-serif-4-latin-wght-normal.woff2')));
const FACE_LAYER = Layer.provideMerge(Face.layer(16), Digest.layerWebCrypto);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(FACE_LAYER, { excludeTestServices: true })('Outline', (methods) => {
    methods.effect(
        'extracts Outline paths matching shaped glyph extents',
        Effect.fnUntraced(function* () {
            const serif = yield* Face.open(Face.Source.make({ data: SOURCE_SERIF_WOFF2 }));
            const style = CharacterStyle.make({ size: 20 });
            const shaped = ShapedText.of(serif, ShapedText.Run.make({ text: 'AV' }), style);
            const outline = Outline.text(shaped.placed(Point.zero), style.size, serif);
            const pathBounds = Option.getOrThrow(outline.bounds());
            const glyphBounds = Option.getOrThrow(shaped.extents());
            assert.closeTo(pathBounds.width, glyphBounds.width, 0.5);
            assert.closeTo(pathBounds.height, glyphBounds.height, 0.5);
        }),
    );
});
