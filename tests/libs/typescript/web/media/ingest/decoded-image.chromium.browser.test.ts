import { assert, it } from '@effect/vitest';
import { DecodedImage } from '@rasm/web-media/ingest/decoded-image';
import { Effect } from 'effect';
import { decode } from 'fast-png';
import { samplePicture } from '#/sample-picture.browser';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'writes a display-p3 primary as it is, under a profile that says so',
    Effect.fnUntraced(function* () {
        const { canvas } = yield* samplePicture(8, 8, [['color(display-p3 1 0 0)', 0, 0]], { colorSpace: 'display-p3' });
        const { encode } = yield* DecodedImage.decode(canvas, 'primary');
        const { blob } = yield* encode({ width: 8, mime: 'image/png' });
        const { data, iccEmbeddedProfile } = decode(yield* Effect.promise(() => blob.arrayBuffer()));

        assert.deepStrictEqual([...data.subarray(0, 4)], [255, 0, 0, 255]);
        assert.include(new TextDecoder('latin1').decode(iccEmbeddedProfile?.profile).replaceAll('\0', ''), 'Display P3');
    }),
);
