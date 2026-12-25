import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect, Struct } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { CalendarCases } from '#/collections/calendar.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const findMeeting = (title: string) => page.getByRole('listitem').filter({ hasText: title });

const measureMeeting = (title: string) => findMeeting(title).element().getBoundingClientRect();

const findDay = (name: string) => page.getByRole('list', { name });

const expectStatus = (text: string) => Effect.promise(() => expect.element(page.getByRole('status', { name: 'Status' })).toHaveTextContent(text));

const press = (name: string) => Effect.promise(() => userEvent.click(page.getByRole('button', { name, exact: true })));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each(Struct.keys(CalendarCases))(
    'has no accessibility finding for %s',
    Effect.fnUntraced(function* (name) {
        const { container } = yield* openCase(CalendarCases[name], { width: 1024, height: 900 });

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);

it.effect(
    'lays meetings of one time side by side, each as tall as it is long',
    Effect.fnUntraced(function* () {
        yield* openCase(CalendarCases.week, { width: 1024, height: 900 });
        const review = measureMeeting('Review');
        const call = measureMeeting('Call');
        const lunch = measureMeeting('Lunch');

        expect(call.left).toBeGreaterThanOrEqual(review.right);
        expect(review.height / call.height).toBeCloseTo(3, 1);
        expect(lunch.width).toBeGreaterThan(review.width * 1.8);
        expect(call.top - review.top).toBeCloseTo(call.height, 0);
        expect(measureMeeting('Early train').bottom).toBeLessThan(review.top);
        expect(findMeeting('Review').element().textContent).toMatch(/10:00.*11:30/v);
        expect(findDay('All day, Saturday, December 26').element().contains(findMeeting('Site visit').element())).toBe(true);
    }),
);

it.effect(
    'draws a month from the first day of the reader’s week, with what does not fit counted',
    Effect.fnUntraced(function* () {
        yield* openCase(CalendarCases.month, { width: 1024, height: 900 });

        const lists = page.getByRole('list').elements();

        expect(lists).toHaveLength(35);
        expect(lists[0]?.getAttribute('aria-label')).toBe('Sunday, November 29');

        const more = page.getByRole('button', { name: 'more events, Thursday, December 10', exact: false });
        const meetings = findDay('Thursday, December 10').getByRole('listitem');

        yield* Effect.promise(() => expect.poll(() => meetings.elements().length - 1 + Number(more.element().textContent.split('+')[1])).toBe(6));
        yield* Effect.promise(() => userEvent.click(more));
        yield* expectStatus('day 2026-12-09T23:00:00.000Z');
    }),
);

it.effect(
    'draws a visit over the days it lasts, and again in the week it runs into',
    Effect.fnUntraced(function* () {
        yield* openCase(CalendarCases.monthBritish, { width: 1024, height: 900 });

        expect(page.getByRole('list').elements()[0]?.getAttribute('aria-label')).toBe('Monday 30 November');

        const [visit, ...others] = page
            .getByText('Site visit')
            .elements()
            .map((element) => element.closest('li'));
        const { width } = findDay('Sunday 27 December').element().getBoundingClientRect();

        expect((visit?.getBoundingClientRect().width ?? 0) / width).toBeCloseTo(2, 1);
        expect(others.map((element) => [element?.parentElement?.getAttribute('aria-label'), element?.getAttribute('aria-hidden')])).toStrictEqual([['Monday 28 December', 'true']]);
    }),
);

it.effect(
    'turns to the month before, and to a day by its number',
    Effect.fnUntraced(function* () {
        yield* openCase(CalendarCases.month, { width: 1024, height: 900 });
        yield* press('Previous');
        yield* expectStatus('month 2026-11-21T23:00:00.000Z');
        yield* press('Sunday, November 22');

        yield* expectStatus('day 2026-11-21T23:00:00.000Z');
    }),
);

it.effect(
    'reads months of the Persian calendar from the right, from Saturday on',
    Effect.fnUntraced(function* () {
        yield* openCase(CalendarCases.monthPersian, { width: 1024, height: 900 });
        const [first, second] = page.getByRole('list').elements();

        expect(first?.getAttribute('aria-label')).toBe('شنبه ۲۸ آذر');
        expect(second?.getBoundingClientRect().right).toBeLessThanOrEqual(first?.getBoundingClientRect().left ?? 0);
    }),
);

it.effect(
    'sets the end of a meeting by keys and by a drag, and starts a new one at the time pressed',
    Effect.fnUntraced(function* () {
        const { keyboard, pointer, coordsIn } = yield* openCase(CalendarCases.week, { width: 1024, height: 900 });
        const end = findMeeting('Review').getByRole('slider');
        yield* Effect.promise(() => expect.element(end).toHaveAttribute('aria-valuetext', expect.stringMatching(/^11:30\sAM$/v)));
        end.element().focus();
        yield* keyboard('{ArrowDown}');
        yield* expectStatus('review until 2026-12-22T11:00:00.000Z');

        const { height } = measureMeeting('Review');
        const pointAt = coordsIn(end);
        yield* pointer({ ...pointAt(5, 2), keys: '[MouseLeft>]' }, pointAt(5, 2 + height / 3), pointAt(5, 2 + (2 * height) / 3), { keys: '[/MouseLeft]' });
        yield* expectStatus('review until 2026-12-22T11:30:00.000Z');

        yield* press('New event');
        yield* expectStatus('new 2026-12-22T07:00:00.000Z 2026-12-22T07:30:00.000Z');
    }),
);

it.live(
    'moves a meeting to the day it is dropped on, at the time it had',
    Effect.fnUntraced(function* () {
        const { pointer } = yield* openCase(CalendarCases.monthMovable, { width: 1024, height: 900 });
        const middle = ({ left, top, width, height }: DOMRect, down = 0) => ({ coords: { x: left + width / 2, y: top + height / 2 + down } });
        const day = findDay('Thursday, December 24').element().getBoundingClientRect();
        yield* Effect.addFinalizer(() => pointer({ keys: '[/MouseLeft]' }));
        yield* pointer({ ...middle(measureMeeting('Call')), keys: '[MouseLeft>]' });
        yield* pointer(middle(measureMeeting('Call'), 12));
        yield* pointer(middle(day));
        yield* pointer(middle(day, 2));
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectStatus('call moved to 2026-12-24T09:30:00.000Z');
    }),
);

it.live.each([
    { name: 'weekMovableLong', title: 'Workshop', step: 'one slot down', measureStep: ({ height }: DOMRect) => ({ x: 0, y: height / 4 }), moved: 'workshop moved to 2026-12-22T09:30:00.000Z' },
    { name: 'monthMovableLong', title: 'Fair', step: 'one day on', measureStep: ({ width }: DOMRect) => ({ x: width / 3, y: 0 }), moved: 'fair moved to 2026-12-08T23:00:00.000Z' },
] as const)(
    'moves $title, gripped at its middle, by the distance it is dragged: $step',
    Effect.fnUntraced(function* ({ name, title, measureStep, moved }) {
        const { pointer } = yield* openCase(CalendarCases[name], { width: 1024, height: 900 });
        const box = measureMeeting(title);
        const step = measureStep(box);
        const gripAt = (share: number) => ({ coords: { x: box.left + box.width / 2 + step.x * share, y: box.top + box.height / 2 + step.y * share } });
        yield* Effect.addFinalizer(() => pointer({ keys: '[/MouseLeft]' }));
        yield* pointer({ ...gripAt(0), keys: '[MouseLeft>]' });
        yield* pointer(gripAt(0.5));
        yield* pointer(gripAt(0.9));
        yield* pointer(gripAt(1));
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectStatus(moved);
    }),
);

it.effect.each([
    { name: 'weekMovable', handle: 'Move Call', nextDay: 'ArrowRight', heard: [/^Call picked up, Tuesday, December 22.*10:30/v, /moved to Tuesday, December 22.*11:00/v, /moved to Wednesday, December 23.*11:00/v, /dropped at Wednesday, December 23.*11:00/v, /^Call move canceled/v] },
    { name: 'weekMovablePersian', handle: 'جابه‌جایی Call', nextDay: 'ArrowLeft', heard: [/^Call برداشته شد، سه\u{200C}شنبه ۱ دی.*۱۰:۳۰/v, /سه\u{200C}شنبه ۱ دی.*۱۱:۰۰ منتقل شد/v, /چهارشنبه ۲ دی.*۱۱:۰۰ منتقل شد/v, /چهارشنبه ۲ دی.*۱۱:۰۰ رها شد/v, /^جابه\u{200C}جایی Call لغو شد/v] },
] as const)(
    'moves a meeting by keys to a later time and the next day, says each place, and gives it back on Escape: $name',
    Effect.fnUntraced(function* ({ name, handle, nextDay, heard: [lifted, later, nextDayLater, dropped, canceled] }) {
        const { container, keyboard } = yield* openCase(CalendarCases[name], { width: 1024, height: 900 });
        const hears = (text: RegExp) => Effect.promise(() => expect.poll(() => container.querySelector(`[aria-live='assertive']`)?.textContent).toMatch(text));
        const lift = Effect.suspend(() => {
            page.getByRole('button', { name: handle, exact: true }).element().focus();

            return keyboard('{Enter}');
        });
        yield* lift;
        yield* hears(lifted);
        yield* keyboard('{ArrowDown}');
        yield* hears(later);
        yield* keyboard(`{${nextDay}}`);
        yield* hears(nextDayLater);
        yield* keyboard('{Escape}');
        yield* hears(canceled);

        expect(page.getByRole('status', { name: 'Status' }).element().textContent).toBe('');

        yield* lift;
        yield* keyboard(`{ArrowDown}{${nextDay}}{Enter}`);
        yield* hears(dropped);
        yield* expectStatus('call moved to 2026-12-23T10:00:00.000Z');
    }),
);
