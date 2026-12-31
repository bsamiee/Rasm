import { assert, describe, it } from '@effect/vitest';
import { assertDefined } from '@effect/vitest/utils';
import { Action } from '@rasm/macos-automation/action';
import { Array, Duration, Result, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeStep = Schema.decodeSync(Action.Step);
const readOutcome = Schema.decodeUnknownResult(Schema.toCodecJson(Action.Outcome));
const readStep = Schema.decodeUnknownResult(Action.Step);
const { validate } = Schema.toStandardSchemaV1(Action.Step, { parseOptions: { errors: 'first' } })['~standard'];

// --- [FIXTURES] ------------------------------------------------------------------------

const KEY = { _tag: 'key', key: 'tab' } as const;
const POINTER = { _tag: 'pointer', pointer: [13, -29] } as const;
const TRAVEL = 'by of 1 or more, within 32 bits, or [0, 0] to lift one pixel scroll';
const UNREAD = { _tag: 'AutomationError', reason: 'refused', values: [], message: 'free memory refused' } as const;

const loaded = (load: unknown) => ({ outcomes: [], state: { _tag: 'running', active: true, status: { _tag: 'responding' }, windows: [] }, released: [], diagnosis: { usage: { $error: UNREAD }, powerAssertions: {}, load, faults: [] } });
const sampled = (reading: object) => ({ processorsIdle: [0.5, null], vmStatistics: { free_count: -4 }, end: { vmStatistics: { free_count: 12 }, swapUsage: { xsu_used: 0 }, loadAverage: [1.5, 1, 0.5], ...reading } });

// --- [TESTS] ---------------------------------------------------------------------------

describe('Action.Step', () => {
    it.each([
        { raw: { ...KEY, hold: 30_000, every: 45_000, count: 3, jitter: 15_000 }, decoded: { ...KEY, modifiers: [], hold: Duration.seconds(30), every: Duration.seconds(45), count: 3, jitter: Duration.seconds(15) } },
        { raw: { _tag: 'key', text: 'a\u0308', hold: 8, edge: 'down', modifiers: ['command'] }, decoded: { _tag: 'key', text: 'a\u0308', hold: Duration.millis(8), edge: 'down', modifiers: ['command'] } },
        { raw: { _tag: 'key', text: 'draw a circle', hold: 0, modifiers: ['shift', 'option'] }, decoded: { _tag: 'key', text: 'draw a circle', hold: Duration.zero, modifiers: ['shift', 'option'] } },
        { raw: { ...POINTER, pointer: [-2_147_483_647, 2_147_483_647], by: [0.5, 0], unit: 'line' }, decoded: { ...POINTER, pointer: [-2_147_483_647, 2_147_483_647], by: [0.5, 0], unit: 'line', modifiers: [] } },
        { raw: { ...POINTER, by: [2_147_483_646, 0] }, decoded: { ...POINTER, by: [2_147_483_646, 0], modifiers: [] } },
        { raw: { ...POINTER, by: [0, -1] }, decoded: { ...POINTER, by: [0, -1], modifiers: [] } },
        { raw: { ...POINTER, by: [0, 0], edge: 'up' }, decoded: { ...POINTER, by: [0, 0], edge: 'up', modifiers: [] } },
        { raw: { ...POINTER, by: [0, 0], edge: 'up', unit: 'pixel', count: 1 }, decoded: { ...POINTER, by: [0, 0], edge: 'up', unit: 'pixel', count: 1, modifiers: [] } },
        { raw: { _tag: 'key', key: 65_534, edge: 'up' }, decoded: { _tag: 'key', key: 65_534, edge: 'up', modifiers: [] } },
        { raw: { ...POINTER, pointer: [13, -29, 1, -1, 1], path: [[17, -20, 0]] }, decoded: { ...POINTER, pointer: [13, -29, 1, -1, 1], path: [[17, -20, 0]], modifiers: [] } },
        { raw: { ...POINTER, pointer: 17, path: [19] }, decoded: { ...POINTER, pointer: 17, path: [19], modifiers: [] } },
        { raw: { _tag: 'press', at: 5, to: 'text', range: { location: 1, length: 2 } }, decoded: { _tag: 'press', at: 5, to: 'text', range: { location: 1, length: 2 } } },
        { raw: { _tag: 'press', at: 5, range: 'selection' }, decoded: { _tag: 'press', at: 5, range: 'selection' } },
    ] as const)('reads $raw', ({ raw, decoded }) => {
        assert.deepStrictEqual(decodeStep(raw), decoded);
    });

    it.each([
        { raw: { ...KEY, hold: 30_001, every: 45_000, count: 3 }, expected: 'run within 2m' },
        { raw: { ...KEY, every: 14, hold: 10, jitter: 5 }, expected: 'every at least hold plus jitter' },
        { raw: { ...KEY, jitter: 1 }, expected: 'jitter only with every' },
        { raw: { _tag: 'key' }, expected: 'key or text' },
        { raw: { ...KEY, text: 'x' }, expected: 'key or text' },
        { raw: { _tag: 'key', text: 'xy', hold: 1 }, expected: 'multi-character text without hold, edge, command, or control' },
        { raw: { _tag: 'key', text: 'xy', edge: 'up' }, expected: 'multi-character text without hold, edge, command, or control' },
        { raw: { _tag: 'key', text: 'xy', modifiers: ['command'] }, expected: 'multi-character text without hold, edge, command, or control' },
        { raw: { _tag: 'key', text: 'xy', modifiers: ['control'] }, expected: 'multi-character text without hold, edge, command, or control' },
        { raw: { ...POINTER, hold: 6, every: 5 }, expected: 'every at least hold plus jitter' },
        { raw: { ...POINTER, pointer: [-2_147_483_648, 0] }, expected: 'coordinates within 32 bits' },
        { raw: { ...POINTER, path: [[0, 2_147_483_648]] }, expected: 'coordinates within 32 bits' },
        { raw: { ...POINTER, by: [0.49, 0.1] }, expected: TRAVEL },
        { raw: { ...POINTER, by: [2_147_483_647, 0] }, expected: TRAVEL },
        { raw: { ...POINTER, by: [0, 0] }, expected: TRAVEL },
        { raw: { ...POINTER, by: [0, 0], edge: 'down' }, expected: TRAVEL },
        { raw: { ...POINTER, by: [0, 0], edge: 'up', unit: 'line' }, expected: TRAVEL },
        { raw: { ...POINTER, by: [0, 0], edge: 'up', count: 2 }, expected: TRAVEL },
        { raw: { ...POINTER, by: [0, 0.49], edge: 'up' }, expected: TRAVEL },
        { raw: { ...POINTER, path: [[15, 32]], count: 2 }, expected: 'path without by or count' },
        { raw: { ...POINTER, path: [[15, 32]], by: [0, 2] }, expected: 'path without by or count' },
        { raw: { ...POINTER, pointer: [13, -29, 0.5], path: [[15, 32]] }, expected: 'pen data on every point of a left press without by' },
        { raw: { ...POINTER, pointer: 5, path: [[15, 32, 0.5]] }, expected: 'pen data on every point of a left press without by' },
        { raw: { ...POINTER, pointer: [13, -29, 0.5], button: 'right' }, expected: 'pen data on every point of a left press without by' },
        { raw: { ...POINTER, pointer: [13, -29, 0.5], by: [2, 1] }, expected: 'pen data on every point of a left press without by' },
        { raw: { _tag: 'press', at: 5, to: false, range: { location: 1, length: 2 } }, expected: 'to as text beside range' },
    ])('refuses $raw, expecting $expected', ({ raw, expected }) => {
        assert.strictEqual(readStep(raw).pipe(Result.flip, Result.getOrThrow).message, `Expected ${expected}`);
    });

    it.each([
        { raw: { ...KEY, count: 0 }, paths: [['count']] },
        { raw: { ...KEY, key: 65_535 }, paths: [['key']] },
        { raw: { ...POINTER, pointer: [13, -29, 1.01] }, paths: [['pointer', 2]] },
        {
            raw: { ...POINTER, pointer: [13, -29, 0.5, -1.01, 0] },
            paths: [
                ['pointer', 2],
                ['pointer', 3],
            ],
        },
        { raw: { _tag: 'hold', modifiers: [], hold: 1 }, paths: [['modifiers', 0]] },
        { raw: { _tag: 'hold', modifiers: ['shift'], hold: 120_001 }, paths: [['hold']] },
    ])('refuses $raw at $paths', async ({ raw, paths }) => {
        const { issues = [] } = await validate(raw);
        assert.deepStrictEqual<unknown>(Array.dedupe(issues.map(({ path }) => path)), paths);
    });
});

describe('Action.Outcome', () => {
    it.each([
        { name: 'a measured zero', load: sampled({ memoryFreePercentage: 0 }), percentage: Result.succeed(0) },
        { name: 'a failed sample beside the readings of its interval', load: sampled({ memoryFreePercentage: { $error: UNREAD } }), percentage: Result.fail('free memory refused') },
    ])('tells apart $name in the free memory of a diagnosis', ({ load, percentage }) => {
        const { diagnosis } = Result.getOrThrow(readOutcome(loaded(load)));
        assertDefined(diagnosis);
        const {
            processorsIdle,
            vmStatistics,
            end: { memoryFreePercentage, ...end },
        } = Result.getOrThrow(diagnosis.load);
        assert.deepStrictEqual({ processorsIdle, vmStatistics }, { processorsIdle: [0.5, null], vmStatistics: { free_count: -4 } });
        assert.deepStrictEqual(end, { vmStatistics: { free_count: 12 }, swapUsage: { xsu_used: 0 }, loadAverage: [1.5, 1, 0.5] });
        assert.deepStrictEqual<Result.Result<number, string>>(
            Result.mapError(memoryFreePercentage, (failure) => failure.message),
            percentage,
        );
    });

    it('preserves the failure of the entire sampling interval', () => {
        const { diagnosis } = Result.getOrThrow(readOutcome(loaded({ $error: { ...UNREAD, message: 'load refused' } })));
        assertDefined(diagnosis);
        assert.strictEqual(Result.getOrThrow(Result.flip(diagnosis.load)).message, 'load refused');
    });

    it.each([{}, { memoryFreePercentage: 0.5 }, { memoryFreePercentage: { $error: UNREAD, value: 0 } }])('refuses an interval with an invalid free memory reading %j', (reading) => {
        const failure = Result.getOrThrow(Result.flip(readOutcome(loaded(sampled(reading)))));
        assert.include(failure.message, 'memoryFreePercentage');
    });
});
