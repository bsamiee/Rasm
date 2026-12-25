import { assert, describe, it } from '@effect/vitest';
import { Action } from '@rasm/macos-automation/action';
import { Capture } from '@rasm/macos-automation/capture';
import { Duration, Result, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeStep = Schema.decodeSync(Action.Step);
const readStep = Schema.decodeUnknownResult(Action.Step);
const readCapture = Schema.decodeUnknownResult(Capture);

// --- [FIXTURES] ------------------------------------------------------------------------

const KEY = { _tag: 'key', key: 'tab' } as const;
const POINTER = { _tag: 'pointer', pointer: [13, -29] } as const;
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

describe('Action.Step', () => {
    it.each([
        { raw: { ...KEY, hold: 30_000, every: 45_000, count: 3, jitter: 15_000 }, decoded: { ...KEY, modifiers: [], hold: Duration.seconds(30), every: Duration.seconds(45), count: 3, jitter: Duration.seconds(15) } },
        { raw: { _tag: 'key', text: 'a\u0308', hold: 8, edge: 'down', modifiers: ['command'] }, decoded: { _tag: 'key', text: 'a\u0308', hold: Duration.millis(8), edge: 'down', modifiers: ['command'] } },
        { raw: { _tag: 'key', text: 'draw a circle', hold: 0, modifiers: ['shift', 'option'] }, decoded: { _tag: 'key', text: 'draw a circle', hold: Duration.zero, modifiers: ['shift', 'option'] } },
        { raw: { ...POINTER, pointer: [-2_147_483_647, 2_147_483_647], by: [0.5, 0], unit: 'line' }, decoded: { ...POINTER, pointer: [-2_147_483_647, 2_147_483_647], by: [0.5, 0], unit: 'line', modifiers: [] } },
        { raw: { ...POINTER, by: [2_147_483_646, 0] }, decoded: { ...POINTER, by: [2_147_483_646, 0], modifiers: [] } },
        { raw: { ...POINTER, by: [0, -1] }, decoded: { ...POINTER, by: [0, -1], modifiers: [] } },
        { raw: { ...POINTER, pointer: [13, -29, 1, -1, 1], path: [[17, -20, 0]] }, decoded: { ...POINTER, pointer: [13, -29, 1, -1, 1], path: [[17, -20, 0]], modifiers: [] } },
        { raw: { ...POINTER, pointer: 17, path: [19] }, decoded: { ...POINTER, pointer: 17, path: [19], modifiers: [] } },
        { raw: { _tag: 'press', at: 5, to: 'text', range: { location: 1, length: 2 } }, decoded: { _tag: 'press', at: 5, to: 'text', range: { location: 1, length: 2 } } },
        { raw: { _tag: 'press', at: 5, range: 'selection' }, decoded: { _tag: 'press', at: 5, range: 'selection' } },
    ] as const)('reads $raw', ({ raw, decoded }) => {
        assert.deepStrictEqual(decodeStep(raw), decoded);
    });

    it.each([
        { raw: { ...KEY, hold: 30_001, every: 45_000, count: 3 }, expected: 'run within' },
        { raw: { ...KEY, every: 14, hold: 10, jitter: 5 }, expected: 'every at least hold plus jitter' },
        { raw: { ...KEY, jitter: 1 }, expected: 'jitter only with every' },
        { raw: { ...KEY, count: 0 }, expected: 'count' },
        { raw: { _tag: 'key' }, expected: 'key or text' },
        { raw: { ...KEY, text: 'x' }, expected: 'key or text' },
        { raw: { _tag: 'key', text: 'xy', hold: 1 }, expected: 'multi-character text without' },
        { raw: { _tag: 'key', text: 'xy', edge: 'up' }, expected: 'multi-character text without' },
        { raw: { _tag: 'key', text: 'xy', modifiers: ['command'] }, expected: 'multi-character text without' },
        { raw: { _tag: 'key', text: 'xy', modifiers: ['control'] }, expected: 'multi-character text without' },
        { raw: { ...POINTER, hold: 6, every: 5 }, expected: 'every at least hold plus jitter' },
        { raw: { ...POINTER, pointer: [-2_147_483_648, 0] }, expected: 'coordinates within 32 bits' },
        { raw: { ...POINTER, path: [[0, 2_147_483_648]] }, expected: 'coordinates within 32 bits' },
        { raw: { ...POINTER, by: [0.49, 0.1] }, expected: 'by of 1 or more' },
        { raw: { ...POINTER, by: [2_147_483_647, 0] }, expected: 'by of 1 or more' },
        { raw: { ...POINTER, path: [[15, 32]], count: 2 }, expected: 'path without by or count' },
        { raw: { ...POINTER, path: [[15, 32]], by: [0, 2] }, expected: 'path without by or count' },
        { raw: { ...POINTER, pointer: [13, -29, 0.5], path: [[15, 32]] }, expected: 'pen data on every point' },
        { raw: { ...POINTER, pointer: 5, path: [[15, 32, 0.5]] }, expected: 'pen data on every point' },
        { raw: { ...POINTER, pointer: [13, -29, 0.5], button: 'right' }, expected: 'left press without by' },
        { raw: { ...POINTER, pointer: [13, -29, 0.5], by: [2, 1] }, expected: 'left press without by' },
        { raw: { ...POINTER, pointer: [13, -29, 1.01] }, expected: 'pointer' },
        { raw: { ...POINTER, pointer: [13, -29, 0.5, -1.01, 0] }, expected: 'pointer' },
        { raw: { _tag: 'press', at: 5, action: 'AXRaise' }, expected: 'action other than AXRaise' },
        { raw: { _tag: 'press', at: 5, to: false, range: { location: 1, length: 2 } }, expected: 'to as text beside range' },
        { raw: { _tag: 'hold', modifiers: [], hold: 1 }, expected: 'modifiers' },
        { raw: { _tag: 'hold', modifiers: ['shift'], hold: 120_001 }, expected: 'hold' },
    ])('refuses $raw: $expected', ({ raw, expected }) => {
        assert.include(readStep(raw).pipe(Result.flip, Result.getOrThrow).message, expected);
    });
});

describe(Capture, () => {
    it.each([
        { raw: { ...RECORDING, longestSide: 0 }, expected: 'longestSide' },
        { raw: { ...RECORDING, source: { _tag: 'windows', numbers: [] } }, expected: 'numbers' },
        { raw: { ...RECORDING, source: { _tag: 'windows', numbers: [4_294_967_296] } }, expected: 'numbers' },
        { raw: { ...RECORDING, mode: { ...RECORDING.mode, keyFrameLimit: 0 } }, expected: 'keyFrameLimit' },
        { raw: { ...RECORDING, mode: { ...RECORDING.mode, duration: 60_001 } }, expected: 'duration' },
    ])('refuses the $expected of $raw', ({ raw, expected }) => {
        assert.include(readCapture(raw).pipe(Result.flip, Result.getOrThrow).message, expected);
    });
});
