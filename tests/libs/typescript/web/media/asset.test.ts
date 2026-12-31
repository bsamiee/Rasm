import { MediaAsset } from '@rasm/web-media/asset';
import { ByteSize, Schema } from 'effect';
import { expect, it } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const jpeg = { mime: 'image/jpeg', width: 640, height: 360, size: ByteSize.bytes(12_000) } as const;

const read = (...renditions: readonly unknown[]) => Schema.decodeUnknownSync(MediaAsset)({ kind: 'image', mime: 'image/jpeg', width: 1280, height: 720, renditions });

// --- [TESTS] ---------------------------------------------------------------------------

it('holds one rendition per format and width, whatever its size in bytes', () => {
    expect(read(jpeg, { ...jpeg, mime: 'image/avif' }, { ...jpeg, width: 320, height: 180 })).toHaveProperty('renditions.length', 3);
    expect(() => read(jpeg, { ...jpeg, size: ByteSize.bytes(9000) })).toThrow('one rendition per format and width');
});
