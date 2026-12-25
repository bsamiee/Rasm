import { assert, describe, it } from '@effect/vitest';
import { Capture } from '@rasm/macos-automation/capture';
import { Array, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { validate } = Schema.toStandardSchemaV1(Capture, { parseOptions: { errors: 'first' } })['~standard'];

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
    ])('refuses $raw at $path alone', async ({ raw, path }) => {
        const { issues = [] } = await validate(raw);
        assert.deepStrictEqual<unknown>(Array.dedupe(issues.map((issue) => issue.path)), [path]);
    });
});
