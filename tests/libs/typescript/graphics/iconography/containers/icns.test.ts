import { assert, describe, it } from '@effect/vitest';
import { Icns } from '@rasm/iconography/containers/icns';
import { Effect } from 'effect';
import { encode } from 'fast-png';

// --- [OPERATIONS] ----------------------------------------------------------------------

const chunk = (tag: string, ...payload: readonly number[]) => Uint8Array.from([...new TextEncoder().encode(tag), ...[24, 16, 8, 0].map((shift) => ((payload.length + 8) >>> shift) & 0xff), ...payload]);

// --- [CONSTANTS] -----------------------------------------------------------------------

const SMALL = encode({ width: 16, height: 16, channels: 4, data: new Uint8Array(4 * 16 ** 2).fill(0xff) });
const IMAGE = chunk('icp4', ...SMALL);
const OPAQUE = Uint8Array.from({ length: 264 }, (_, index) => index);
const INFO = chunk('info', ...OPAQUE);
const VERSION = chunk('icnV', 0x41, 0x2c, 0, 0);
const CONTENTS = chunk('TOC ', ...IMAGE.subarray(0, 8), ...INFO.subarray(0, 8));
const FILE = chunk('icns', ...CONTENTS, ...IMAGE, ...INFO, ...VERSION);
const ICON = Icns.make({ entries: [Icns.Entry.cases.Image.make({ type: 'icp4', png: SMALL }), Icns.Entry.cases.Opaque.make({ tag: 'info', bytes: OPAQUE })], version: 10.75 });

// --- [TESTS] ---------------------------------------------------------------------------

describe(Icns, () => {
    it.effect(
        'writes its contents, images, opaque chunks, and version as chunks',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* ICON.encode(), FILE);
        }),
    );

    it.effect.each([
        { form: 'a table of contents', file: FILE, icon: ICON },
        { form: 'no table of contents', file: chunk('icns', ...IMAGE, ...INFO, ...VERSION), icon: Icns.make({ ...ICON, toc: false }) },
    ])(
        'reads a file with $form',
        Effect.fnUntraced(function* ({ file, icon }) {
            assert.deepStrictEqual(yield* Icns.decode(file), icon);
        }),
    );

    it.effect.each([
        { fault: 'contents that list other chunks', file: chunk('icns', ...CONTENTS, ...IMAGE), reason: { _tag: 'Malformed', format: 'icns' } },
        { fault: 'bytes after its last chunk', file: Uint8Array.from([...FILE, 0]), reason: { _tag: 'Malformed', format: 'icns' } },
        { fault: 'two versions', file: chunk('icns', ...IMAGE, ...VERSION, ...VERSION), reason: { _tag: 'Conflict', key: 'icnV' } },
        { fault: 'an image whose checksum fails', file: chunk('icns', ...IMAGE.with(8 + 29, Number(IMAGE[8 + 29]) ^ 0xff)), reason: { _tag: 'Malformed', format: 'png' } },
    ] as const)(
        'refuses to read $fault',
        Effect.fnUntraced(function* ({ file, reason }) {
            assert.deepStrictEqual((yield* Effect.flip(Icns.decode(file))).reason, reason);
        }),
    );

    it.effect.each([
        { fault: 'one type twice', entries: [ICON.entries[0], ICON.entries[0]], reason: { _tag: 'Conflict', key: 'icp4' } },
        { fault: 'an image of 16 pixels as 16 points at twice the scale', entries: [Icns.Entry.cases.Image.make({ type: 'ic11', png: SMALL })], reason: { _tag: 'Bounds', quantity: 'width', received: 16, minimum: 32, maximum: 32 } },
    ] as const)(
        'refuses to write $fault',
        Effect.fnUntraced(function* ({ entries, reason }) {
            assert.deepStrictEqual((yield* Effect.flip(Icns.make({ entries }).encode())).reason, reason);
        }),
    );
});
