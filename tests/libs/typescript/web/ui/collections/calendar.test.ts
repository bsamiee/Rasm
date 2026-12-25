import { assert, it } from '@effect/vitest';
import { CollectionCalendar } from '@rasm/web-ui/collections/calendar';
import { DateTime, Record } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const span = { start: DateTime.makeUnsafe('2026-12-22T09:00:00Z'), end: DateTime.makeUnsafe('2026-12-22T10:30:00Z') };

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { target: '2026-12-24', start: '2026-12-24T09:00:00.000Z', end: '2026-12-24T10:30:00.000Z', keeps: 'its time' },
    { target: '2027-07-01', start: '2027-07-01T08:00:00.000Z', end: '2027-07-01T09:30:00.000Z', keeps: 'its local time in summer' },
    { target: '2026-12-24T14:30+01:00[Europe/Berlin]', start: '2026-12-24T13:30:00.000Z', end: '2026-12-24T15:00:00.000Z', keeps: 'its length' },
])('keeps $keeps when a meeting is dropped on $target', ({ target, start, end }) => {
    assert.deepStrictEqual(Record.map(CollectionCalendar.moveSpan(span, target, 'Europe/Berlin'), DateTime.formatIso), { start, end });
});
