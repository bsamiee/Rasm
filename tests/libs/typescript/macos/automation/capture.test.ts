import { assert, describe, it } from '@effect/vitest';
import { Capture } from '@rasm/macos-automation/capture';
import { Schema } from 'effect';
import { refusedPaths } from '#/refused-paths';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readCapture = Schema.decodeUnknownResult(Capture);

// --- [FIXTURES] ------------------------------------------------------------------------

const RECORDING = {
    source: {
        _tag: 'region',
        frame: [
            [-3, 5],
            [80, 40],
        ],
    },
    mode: { _tag: 'recording', keyFrameLimit: 3, duration: 60_000 },
} as const;

// --- [TESTS] ---------------------------------------------------------------------------

describe(Capture, () => {
    it.each([
        { raw: { ...RECORDING, longestSide: 0 }, path: ['longestSide'] },
        { raw: { ...RECORDING, source: { _tag: 'windows', numbers: [] } }, path: ['source', 'numbers', 0] },
        { raw: { ...RECORDING, source: { _tag: 'windows', numbers: [4_294_967_296] } }, path: ['source', 'numbers', 0] },
        { raw: { ...RECORDING, mode: { ...RECORDING.mode, keyFrameLimit: 0 } }, path: ['mode', 'keyFrameLimit'] },
        { raw: { ...RECORDING, mode: { ...RECORDING.mode, duration: 0 } }, path: ['mode', 'duration'] },
    ])('refuses $raw at $path alone', ({ raw, path }) => {
        assert.deepStrictEqual(refusedPaths(readCapture(raw)), [path]);
    });
});
