import { assert, describe, it } from '@effect/vitest';
import { Icns } from '@rasm/iconography/containers/icns';
import { Effect, Option } from 'effect';
import { encode } from 'fast-png';

// --- [FIXTURES] ------------------------------------------------------------------------

const chunk = (tag: string, ...payload: readonly number[]) => Uint8Array.from([...new TextEncoder().encode(tag), ...[24, 16, 8, 0].map((shift) => ((payload.length + 8) >>> shift) & 0xff), ...payload]);
const SMALL = encode({ width: 16, height: 16, channels: 4, data: new Uint8Array(4 * 16 ** 2).fill(0xff) });
const IMAGE = chunk('icp4', ...SMALL);
const INFO = Uint8Array.from({ length: 264 }, (_, index) => index);
const CONTENTS = chunk('TOC ', ...IMAGE.subarray(0, 8), ...chunk('info', ...INFO).subarray(0, 8));
const FILE = chunk('icns', ...CONTENTS, ...IMAGE, ...chunk('info', ...INFO));
const ICON = Icns.make({
    chunks: [
        { tag: 'icp4', bytes: SMALL },
        { tag: 'info', bytes: INFO },
    ],
});

// --- [TESTS] ---------------------------------------------------------------------------

describe(Icns, () => {
    it('writes a table of contents ahead of its chunks', () => {
        assert.deepStrictEqual(ICON.encode(), FILE);
    });

    it.effect.each([
        { form: 'a table of contents', file: FILE },
        { form: 'no table of contents', file: chunk('icns', ...IMAGE, ...chunk('info', ...INFO)) },
    ])(
        'reads a file with $form, its images apart from chunks of other data',
        Effect.fnUntraced(function* ({ file }) {
            const icns = yield* Icns.decode(file);
            assert.deepStrictEqual([icns, icns.images()], [ICON, { icp4: SMALL }]);
        }),
    );

    it.effect.each([
        { fault: 'bytes after its last chunk', file: Uint8Array.from([...FILE, 0]) },
        { fault: 'a chunk longer than the file', file: FILE.with(FILE.length - 264 - 1, 0xff) },
        { fault: 'one type twice', file: chunk('icns', ...IMAGE, ...IMAGE) },
    ])(
        'refuses to read $fault',
        Effect.fnUntraced(function* ({ file }) {
            assert.deepStrictEqual((yield* Effect.flip(Icns.decode(file))).reason, { _tag: 'Malformed', format: 'icns' });
        }),
    );

    it('refuses an image of 16 pixels as 16 points at twice the scale', () => {
        assert.deepStrictEqual(
            (['icp4', 'ic11'] as const).map((tag) => Option.isSome(Icns.makeOption({ chunks: [{ tag, bytes: SMALL }] }))),
            [true, false],
        );
    });
});
