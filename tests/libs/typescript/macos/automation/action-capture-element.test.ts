import { assert, describe, it } from '@effect/vitest';
import { Action } from '@rasm/macos-automation/action';
import { Instance } from '@rasm/macos-automation/application/instance';
import { Capture } from '@rasm/macos-automation/capture';
import { Element } from '@rasm/macos-automation/interface/element';
import { omitDefault } from '@rasm/macos-automation/omit-default';
import { Duration, Result, Schema, Struct } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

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

// --- [MODELS] --------------------------------------------------------------------------

const Defaults = Schema.Struct({
    enabled: omitDefault(Schema.Boolean, true),
    labels: omitDefault.list(Schema.String),
    count: omitDefault(Schema.Int, 3),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const instance = (pid: string, url: string, options: Partial<Pick<Instance, 'state' | 'identifier'>> = {}) =>
    Instance.make({
        instance: Schema.decodeSync(Instance.fields.instance)(pid),
        identifier: options.identifier ?? 'example.canvas',
        url: new URL(url),
        state: options.state ?? { _tag: 'running', active: false, status: { _tag: 'responding' }, windows: [] },
        listeningPorts: Result.succeed([]),
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Action.Step', () => {
    it.each([
        { raw: { ...KEY, hold: 30_000, every: 45_000, count: 3, jitter: 15_000 }, decoded: { ...KEY, modifiers: [], hold: Duration.seconds(30), every: Duration.seconds(45), count: 3, jitter: Duration.seconds(15) } },
        { raw: { _tag: 'key', text: 'a\u0308', hold: 8, edge: 'down', modifiers: ['shift'] }, decoded: { _tag: 'key', text: 'a\u0308', hold: Duration.millis(8), edge: 'down', modifiers: ['shift'] } },
        { raw: { _tag: 'key', text: 'draw a circle', modifiers: ['shift', 'option'] }, decoded: { _tag: 'key', text: 'draw a circle', modifiers: ['shift', 'option'] } },
        { raw: { ...POINTER, pointer: [-2_147_483_647, 2_147_483_647], by: [0, -1], unit: 'line' }, decoded: { ...POINTER, pointer: [-2_147_483_647, 2_147_483_647], by: [0, -1], unit: 'line', modifiers: [] } },
        { raw: { ...POINTER, pointer: [13, -29, 1, -1, 1], path: [[17, -20, 0]] }, decoded: { ...POINTER, pointer: [13, -29, 1, -1, 1], path: [[17, -20, 0]], modifiers: [] } },
        { raw: { ...POINTER, pointer: 17, path: [19] }, decoded: { ...POINTER, pointer: 17, path: [19], modifiers: [] } },
    ] as const)('decodes $raw at the legal boundary unchanged except for typed defaults and durations', ({ raw, decoded }) => {
        assert.deepStrictEqual(Schema.decodeSync(Action.Step)(raw), decoded);
    });

    it.each([
        { raw: { ...KEY, hold: 30_001, every: 45_000, count: 3 }, expected: 'run within' },
        { raw: { ...KEY, every: 14, hold: 10, jitter: 5 }, expected: 'every at least hold plus jitter' },
        { raw: { ...KEY, jitter: 1 }, expected: 'jitter only with every' },
        { raw: { ...KEY, count: 0 }, expected: 'count' },
        { raw: { _tag: 'key' }, expected: 'key or text' },
        { raw: { ...KEY, text: 'x' }, expected: 'key or text' },
        { raw: { _tag: 'key', text: 'xy', hold: 1 }, expected: 'multi-character text' },
        { raw: { _tag: 'key', text: 'xy', edge: 'up' }, expected: 'multi-character text' },
        { raw: { _tag: 'key', text: 'xy', modifiers: ['command'] }, expected: 'multi-character text' },
        { raw: { _tag: 'key', text: 'xy', modifiers: ['control'] }, expected: 'multi-character text' },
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
    ])('refuses $raw because of $expected', ({ raw, expected }) => {
        const error = Schema.decodeUnknownResult(Action.Step)(raw).pipe(Result.flip, Result.getOrThrow);
        assert.include(error.message, expected);
    });
});

describe(Capture, () => {
    it.each([
        { raw: { ...RECORDING, longestSide: 0 }, expected: 'longestSide' },
        { raw: { ...RECORDING, source: { _tag: 'windows', numbers: [] } }, expected: 'numbers' },
        { raw: { ...RECORDING, source: { _tag: 'windows', numbers: [4_294_967_296] } }, expected: 'numbers' },
        { raw: { ...RECORDING, mode: { ...RECORDING.mode, keyFrameLimit: 0 } }, expected: 'keyFrameLimit' },
        { raw: { ...RECORDING, mode: { ...RECORDING.mode, duration: 60_001 } }, expected: 'duration' },
    ])('rejects $raw at $expected', ({ raw, expected }) => {
        assert.include(Schema.decodeUnknownResult(Capture)(raw).pipe(Result.flip, Result.getOrThrow).message, expected);
    });
});

describe(Element.Shortcut, () => {
    it('accepts a grapheme of several code points as one key', () => {
        assert.deepStrictEqual(Schema.decodeSync(Element.Shortcut)({ key: '👩‍🎨' }), { key: '👩‍🎨', modifiers: [] });
    });

    it.each(['f20', 65_536])('rejects %s rather than treating it as a key', (key) => {
        assert.include(Schema.decodeResult(Element.Shortcut)({ key }).pipe(Result.flip, Result.getOrThrow).message, 'key');
    });
});

describe(Instance.forApplication, () => {
    const target = { url: new URL('file:///samples/Canvas.app'), identifier: 'example.canvas' };
    const own = instance('10@100', 'file:///samples/Canvas.app');
    const held = instance('20@200', 'file:///samples/Copy.app');
    const foreign = instance('30@300', 'file:///samples/Other.app');
    const exited = instance('40@400', 'file:///samples/Canvas.app', { state: { _tag: 'exited', termination: { _tag: 'status', status: 0 } } });
    const unrelated = instance('50@500', 'file:///samples/Other.app', { identifier: 'example.palette' });

    it.each([
        { rows: [own, held, foreign, exited, unrelated], matched: ['10@100'], foreign: ['30@300'] },
        { rows: [held, foreign, exited, unrelated], matched: ['20@200'], foreign: ['30@300'] },
    ])('classifies application instances among $rows', ({ rows, matched, foreign: other }) => {
        const result = Instance.forApplication(rows, ({ instance: id }) => id === held.instance)(target);
        assert.deepStrictEqual({ matched: result.matched.map(Struct.get('instance')), foreign: result.foreign.map(Struct.get('instance')) }, { matched, foreign: other });
    });
});

describe(omitDefault, () => {
    it.each([
        { raw: { enabled: true, labels: [], count: 3 }, decoded: { enabled: true, labels: [], count: 3 }, encoded: {} },
        { raw: { enabled: false, labels: ['circle'], count: 0 }, decoded: { enabled: false, labels: ['circle'], count: 0 }, encoded: { enabled: false, labels: ['circle'], count: 0 } },
    ])('canonically omits only default-valued properties in $raw', ({ raw, decoded, encoded }) => {
        const value = Schema.decodeSync(Defaults)(raw);
        assert.deepStrictEqual(value, decoded);
        assert.deepStrictEqual(Schema.encodeSync(Defaults)(value), encoded);
    });
});
