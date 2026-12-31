import { assert, describe, it } from '@effect/vitest';
import { assertFailure } from '@effect/vitest/utils';
import { Icns } from '@rasm/iconography/formats/icns';
import { Result, Struct } from 'effect';
import { encode } from 'fast-png';

// --- [FIXTURES] ------------------------------------------------------------------------

const chunk = (type: string, ...payload: readonly number[]) => Uint8Array.from([...new TextEncoder().encode(type), ...[24, 16, 8, 0].map((shift) => ((payload.length + 8) >>> shift) & 0xff), ...payload]);

const INFO = Uint8Array.from({ length: 264 }, (_, index) => index);
const SMALL = encode({ width: 16, height: 16, channels: 4, data: new Uint8Array(4 * 16 ** 2).fill(0xff) });
const IMAGE = chunk('icp4', ...SMALL);
const BARE = chunk('icns', ...IMAGE, ...chunk('info', ...INFO));
const CONTENTS = chunk('TOC ', ...IMAGE.subarray(0, 8), ...chunk('info', ...INFO).subarray(0, 8));
const FILE = chunk('icns', ...CONTENTS, ...IMAGE, ...chunk('info', ...INFO));

const ICON = Icns.make({
    chunks: [
        { type: 'icp4', bytes: SMALL },
        { type: 'info', bytes: INFO },
    ],
});

// --- [TESTS] ---------------------------------------------------------------------------

describe(Icns, () => {
    it('writes a table of contents ahead of its chunks, or its chunks alone', () => {
        assert.deepStrictEqual([ICON.encode(), ICON.encode({ contents: false })], [FILE, BARE]);
    });

    it.each([
        { form: 'a table of contents', file: FILE },
        { form: 'no table of contents', file: BARE },
    ])('reads a file with $form, its images apart from chunks of other data', ({ file }) => {
        const icns = Result.getOrThrow(Icns.decode(file));
        assert.deepStrictEqual([icns, icns.images()], [ICON, { icp4: SMALL }]);
    });

    it.each([
        { fault: 'bytes after its last chunk', file: Uint8Array.from([...FILE, 0]) },
        { fault: 'a chunk longer than the file', file: FILE.with(FILE.length - 264 - 1, 0xff) },
        { fault: 'one type twice', file: chunk('icns', ...IMAGE, ...IMAGE) },
        { fault: 'an image of other pixels than its type', file: chunk('icns', ...chunk('ic11', ...SMALL)) },
        { fault: 'an image with one byte changed', file: chunk('icns', ...chunk('icp4', ...SMALL.map((byte, index) => byte ^ Number(index === SMALL.length - 20)))) },
        { fault: 'an image cut short', file: chunk('icns', ...chunk('icp4', ...SMALL.subarray(0, -1))) },
    ])('refuses to read $fault', ({ file }) => {
        assertFailure(Result.mapError(Icns.decode(file), Struct.get('reason')), { _tag: 'Malformed', format: 'icns' });
    });

    it.each([
        { images: 'an image of 16 pixels as 16 points at twice the scale', files: { icp4: SMALL, ic11: SMALL }, reason: { _tag: 'Bounds', quantity: 'ic11', received: 16, minimum: 32, maximum: 32 } },
        { images: 'no image', files: {}, reason: { _tag: 'Missing', names: ['image'] } },
    ] as const)('packs PNG files by their type, and refuses $images', ({ files, reason }) => {
        assert.deepStrictEqual(Result.getOrThrow(Icns.of({ icp4: SMALL })).images(), { icp4: SMALL });
        assertFailure(Result.mapError(Icns.of(files), Struct.get('reason')), reason);
    });
});
