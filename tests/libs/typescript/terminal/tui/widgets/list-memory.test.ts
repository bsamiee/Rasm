import { getHeapStatistics, setFlagsFromString } from 'node:v8';
import { runInNewContext } from 'node:vm';
import { OpenTuiPlay, TestOpenTuiEvents } from '@effect/ui-opentui/testing';
import { assert, it } from '@effect/vitest';
import { TuiHost } from '@rasm/tui/host';
import { TuiList } from '@rasm/tui/widgets/list';
import { Array, Effect, Layer, Predicate, Schema } from 'effect';
import { Locator, TestHost } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const ROWS = 3;

// --- [OPERATIONS] ----------------------------------------------------------------------

setFlagsFromString('--expose-gc');
const collect = Schema.decodeUnknownSync(Schema.declare((value): value is () => void => Predicate.isFunction(value)))(runInNewContext('gc'));

// --- [FIXTURES] ------------------------------------------------------------------------

const host = TuiHost.layerHeadless({ width: 40, height: ROWS + 2, theme: { depth: 24 } }).pipe(Layer.provideMerge(TestOpenTuiEvents.layer), Layer.provideMerge(TestHost.layer()));

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'holds the results of its last search alone',
    Effect.fnUntraced(function* () {
        const items = Array.makeBy(10_000, (index) => ({ id: `${index}`, label: `Sheet ${index}` }));
        const root = yield* OpenTuiPlay.make(TuiList, { items, filter: {}, framed: false });
        root.root.send({ _tag: 'Resized', height: ROWS });
        const heapSizeAfter = Effect.fnUntraced(function* (queryFor: (digit: number) => string) {
            yield* Effect.forEach(
                Array.range(1, 9),
                (digit) => {
                    root.root.send({ _tag: 'Queried', query: queryFor(digit) });
                    return root.expect(Locator.text(`Sheet ${digit}`, { exact: false })).toHaveCount(ROWS);
                },
                { discard: true },
            );
            collect();
            return getHeapStatistics().used_heap_size;
        });
        const initialSize = yield* heapSizeAfter((digit) => `sheet ${digit}`);
        assert.isBelow((yield* heapSizeAfter((digit) => `Sheet ${digit}`)) - initialSize, items.length * 100);
    }, Effect.provide(host)),
);
