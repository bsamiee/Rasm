import { it } from '@effect/vitest';
import { MediaAsset } from '@rasm/web-media/asset';
import { Array, ByteSize, DateTime, Duration, Option, Schema } from 'effect';
import { describe, expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const jpeg = { mime: 'image/jpeg', width: 640, height: 360, size: ByteSize.bytes(12_000) } as const;
const base = { width: 1280, height: 720, mime: 'image/jpeg', kind: 'image', renditions: [jpeg] } as const;

// --- [TESTS] ---------------------------------------------------------------------------

describe('media assets', () => {
    it('decodes each media kind with its native timed, framed and rendition payload', () => {
        const image = { ...base, metadata: { captured: '2024-04-13T15:42:07.000+03:30', creator: 'Architect' } };
        const assets = [
            image,
            { kind: 'video', mime: 'video/mp4', width: 1920, height: 1080, hasAudio: true, duration: 2500, type: 'video/mp4; codecs="avc1.640028"', dynamicRange: { _tag: 'High', transfer: 'pq' }, poster: [jpeg] },
            { kind: 'audio', mime: 'audio/wav', duration: 750, type: 'audio/wav', peaks: 'AH+A/w==', poster: [] },
            { kind: 'model', mime: 'model/gltf-binary', poster: [jpeg], color: '#aabbcc' },
        ] as const satisfies readonly (typeof MediaAsset.Encoded)[];
        const codec = Schema.Array(MediaAsset);
        const decoded = Schema.decodeSync(codec)(assets);

        expect(
            decoded.map(
                MediaAsset.match({
                    image: (asset) => Option.fromUndefinedOr(asset.metadata?.captured).pipe(Option.getOrThrow, DateTime.formatIsoZoned),
                    video: (asset) => [Duration.toMillis(asset.duration), asset.dynamicRange, asset.poster[0]?.width],
                    audio: (asset) => [Duration.toMillis(asset.duration), Array.fromIterable(asset.peaks)],
                    model: (asset) => [asset.color, asset.poster[0]?.mime],
                }),
            ),
        ).toStrictEqual([image.metadata.captured, [2500, { _tag: 'High', transfer: 'pq' }, 640], [750, [0, 127, 128, 255]], ['#aabbcc', 'image/jpeg']]);
        expect(Schema.encodeSync(codec)(decoded)).toStrictEqual(assets);
    });

    it.each([
        { name: 'wrong MIME family', input: { ...base, mime: 'video/mp4' } },
        { name: 'duplicate format and width despite different byte size', input: { ...base, renditions: [jpeg, { ...jpeg, size: ByteSize.bytes(9000) }] } },
    ])('rejects $name', ({ input }) => {
        expect(() => Schema.decodeUnknownSync(MediaAsset)(input)).toThrow(Schema.SchemaError);
    });

    it('accepts equal rendition widths across distinct codecs and equal codecs across widths', () => {
        const renditions = [jpeg, { ...jpeg, mime: 'image/avif' }, { ...jpeg, width: 320, height: 180 }] as const;
        const asset = Schema.decodeSync(MediaAsset.cases.image)({ ...base, renditions });

        expect(Schema.encodeSync(MediaAsset.cases.image)(asset).renditions).toStrictEqual(renditions);
    });
});
