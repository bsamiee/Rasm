import { assert, describe, it } from '@effect/vitest';
import { Capture } from '@rasm/macos-automation/capture';
import { Array, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const image = Schema.toStandardSchemaV1(Capture.Image, { parseOptions: { errors: 'first' } })['~standard'];
const { validate } = Schema.toStandardSchemaV1(Capture, { parseOptions: { errors: 'first' } })['~standard'];

// --- [FIXTURES] ------------------------------------------------------------------------

const FRAME = [
    [0, 0],
    [40, 20],
] as const;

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

    it.each([
        { range: [4, 4], paths: [] },
        { range: [0, Number.MAX_SAFE_INTEGER], paths: [] },
        { range: [4, 2], paths: [['tables', 0, 'rows', 0, 0, 'rowRange']] },
    ] as const)('reads the rows $range of a table cell as its first and last one', async ({ range, paths }) => {
        const { issues = [] } = await image.validate({ png: Uint8Array.of(1), width: 40, height: 20, frame: FRAME, windows: [7], backingStore: true, tables: [{ frame: FRAME, rows: [[{ text: 'Cell', frame: FRAME, rowRange: range, columnRange: [0, 0] }]] }] });
        assert.deepStrictEqual<unknown>(Array.dedupe(issues.map((issue) => issue.path)), paths);
    });
});
