import '@rasm/web-ui/styles/ui.css';
import 'virtual:@rasm/web-ui/theme.css';
import { assert, it } from '@effect/vitest';
import { NamedStates } from '@rasm/testing/web/named-states';
import { Effect, Record } from 'effect';
import { FilterBarCases } from '#/collections/filter-bar.cases';

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each(Record.toEntries(FilterBarCases).map(([name, state]) => ({ name, state })))(
    'shows $name filters without a fault of access, a layout per frame, travel under reduced motion or a listener left behind',
    Effect.fnUntraced(function* ({ state }) {
        assert.deepStrictEqual(yield* NamedStates.faults(state), []);
    }),
);
