import { Format } from '@rasm/intl/format';
import { Locale } from '@rasm/intl/locale';
import { translate } from '@rasm/intl/translate';
import { Move } from '@rasm/web-interaction/pointer/move';
import { Array, DateTime, Duration, Effect, Equal, Match, Number, Order, Result, Schedule, Schema, Stream, Tuple, UndefinedOr } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlKeyboard, HtmlMount } from 'effect/ui/html';
import type { Collection } from '#/collection';
import type { Localized } from '#/localized';
import { Part } from '#/part';

// --- [VALUES] --------------------------------------------------------------------------

const minutesPerDay = Duration.toMinutes('1 day');

const twoLineMinutes = 45;

const initialLaneCount = 3;

const Period = Schema.Literals(['day', 'week', 'month']);

const titleFormats: Readonly<Record<typeof Period.Type, Intl.DateTimeFormatOptions>> = { day: { weekday: 'long', day: 'numeric', month: 'long', year: 'numeric' }, week: { day: 'numeric', month: 'long', year: 'numeric' }, month: { month: 'long', year: 'numeric' } };

const dateFormat: Intl.DateTimeFormatOptions = { weekday: 'long', day: 'numeric', month: 'long' };

const timeFormat: Intl.DateTimeFormatOptions = { hour: 'numeric', minute: 'numeric' };

const periodDurations: Readonly<Record<typeof Period.Type, Temporal.DurationLike>> = { day: { days: 1 }, week: { weeks: 1 }, month: { months: 1 } };

// --- [TYPES] ---------------------------------------------------------------------------

const View = Schema.Struct({ period: Period, date: Schema.DateTimeUtc });

const Range = Schema.Struct({ start: Schema.DateTimeUtc, end: Schema.DateTimeUtc });

const EventRange = Schema.Struct({ id: Schema.String, ...Range.fields });

const Resize = Schema.Struct({ id: Schema.String, minutes: Schema.Finite });

const eventFields = { ChangedView: { view: View }, ChangedRange: EventRange.fields, RequestedEvent: { range: Range } };

const Events = UiSchema.TaggedEnum(eventFields);

const Message = UiSchema.TaggedEnum({ Ticked: { now: Schema.DateTimeUtc }, Measured: { laneCount: Schema.Int, height: Schema.Finite }, Resized: Resize.fields, CancelledResize: {}, ...eventFields });

interface Span {
    readonly start: DateTime.DateTime;
    readonly end?: DateTime.DateTime | undefined;
    readonly allDay?: boolean | undefined;
}

interface CollectionCalendar<Item, Msg> {
    readonly span: (item: Item) => Span | null;
    readonly timeZone: string;
    readonly view?: typeof View.Type | undefined;
    readonly onView?: ((view: typeof View.Type) => NoInfer<Msg>) | undefined;
    readonly hours?: { readonly start: number; readonly end: number } | undefined;
    readonly slotDuration?: Duration.Input | undefined;
    readonly onSpan?: ((range: typeof EventRange.Type) => NoInfer<Msg>) | undefined;
    readonly onCreate?: ((range: typeof Range.Type) => NoInfer<Msg>) | undefined;
}

interface CalendarEvent {
    readonly id: string;
    readonly start: Temporal.ZonedDateTime;
    readonly end: Temporal.ZonedDateTime;
    readonly multiDay: boolean;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const texts = translate(
    'en',
    {
        previous: 'Previous',
        next: 'Next',
        today: 'Today',
        newEvent: 'New event',
        period: 'Period',
        day: 'Day',
        week: 'Week',
        month: 'Month',
        allDay: 'All day',
        moreEvents: ({ count, date }: { readonly count: number; readonly date: string }, format: Format) => `${format.count(count, { one: 'more event', other: 'more events' })}, ${date}`,
        endTime: 'End time',
    },
    {
        ar: { previous: 'السابق', next: 'التالي', today: 'اليوم', newEvent: 'حدث جديد', period: 'الفترة', day: 'يوم', week: 'أسبوع', month: 'شهر', allDay: 'طوال اليوم', moreEvents: ({ count, date }, format) => `${format.number(count)} من الأحداث الأخرى، ${date}`, endTime: 'وقت الانتهاء' },
        fa: { previous: 'قبلی', next: 'بعدی', today: 'امروز', newEvent: 'رویداد جدید', period: 'بازه', day: 'روز', week: 'هفته', month: 'ماه', allDay: 'تمام روز', moreEvents: ({ count, date }, format) => `${format.number(count)} رویداد دیگر، ${date}`, endTime: 'زمان پایان' },
    },
);

// --- [DATES]

const toZoned = (instant: DateTime.DateTime, timeZone: string, calendar: string) => Temporal.Instant.fromEpochMilliseconds(DateTime.toEpochMillis(instant)).toZonedDateTimeISO(timeZone).withCalendar(calendar);

const toUtc = ({ epochMilliseconds }: Temporal.ZonedDateTime): DateTime.Utc => DateTime.makeUnsafe(epochMilliseconds);

const formatIsoDate = (date: Temporal.PlainDate) => date.withCalendar('iso8601').toString();

const minuteOfDay = ({ hour, minute }: Temporal.ZonedDateTime) => hour * 60 + minute;

const startOfWeek = (date: Temporal.PlainDate, firstDay: number) => date.subtract({ days: (date.dayOfWeek - firstDay + date.daysInWeek) % date.daysInWeek });

const listDays = (start: Temporal.PlainDate, count: number) => Array.makeBy(count, (index) => start.add({ days: index }));

const listWeeks = (date: Temporal.PlainDate, period: typeof Period.Type, firstDay: number): readonly Array.NonEmptyReadonlyArray<Temporal.PlainDate>[] =>
    Match.value(period).pipe(
        Match.when('day', () => [Array.of(date)]),
        Match.when('week', () => [listDays(startOfWeek(date, firstDay), date.daysInWeek)]),
        Match.when('month', () => {
            const firstOfMonth = date.with({ day: 1 });
            const start = startOfWeek(firstOfMonth, firstDay);
            return Array.chunksOf(listDays(start, Math.ceil((start.until(firstOfMonth).days + date.daysInMonth) / date.daysInWeek) * date.daysInWeek), date.daysInWeek);
        }),
        Match.exhaustive,
    );

const readTarget = (target: string) => (target.includes('T') ? Temporal.ZonedDateTime.from(target) : Temporal.PlainDate.from(target));

const moveSpan = ({ start, end = start }: Span, target: string, timeZone: string): typeof Range.Type => {
    const previousStart = toZoned(start, timeZone, 'iso8601');
    const destination = readTarget(target);
    const nextStart = destination instanceof Temporal.PlainDate ? destination.toZonedDateTime({ timeZone, plainTime: previousStart.toPlainTime() }) : destination;
    return { start: toUtc(nextStart), end: toUtc(nextStart.add(previousStart.until(toZoned(end, timeZone, 'iso8601'), { largestUnit: 'days' }))) };
};

const labelTarget = (target: string, locale: Intl.Locale) => {
    const destination = readTarget(target);
    const format = Format.of(locale);
    return destination instanceof Temporal.PlainDate ? format.date(destination, dateFormat) : format.date(destination.toPlainDateTime(), { ...dateFormat, ...timeFormat });
};

// --- [LANES]

const assignLanes = <A extends { readonly start: number; readonly end: number }>(segments: readonly A[]) =>
    Array.mapAccum(Array.sort(segments, Order.Struct({ start: Number.Order, end: Order.flip(Number.Order) })), { laneEnds: Array.empty<number>(), group: 0 }, ({ laneEnds, group }, segment) => {
        const isSeparate = laneEnds.every((end) => end <= segment.start);
        const freeLane = laneEnds.findIndex((end) => end <= segment.start);
        const lane = freeLane === -1 ? laneEnds.length : freeLane;
        const next = isSeparate ? { laneEnds: [segment.end], group: group + 1 } : { laneEnds: laneEnds.toSpliced(lane, 1, segment.end), group };
        return Tuple.make(next, { ...segment, lane: isSeparate ? 0 : lane, group: next.group });
    })[1];

const arrangeDays = (events: readonly CalendarEvent[], days: Array.NonEmptyReadonlyArray<Temporal.PlainDate>) => {
    const firstDay = days[0].withCalendar('iso8601');
    const dayIndex = (time: Temporal.ZonedDateTime) => firstDay.until(time.toPlainDate().withCalendar('iso8601')).days;
    return assignLanes(
        events
            .map((event) => ({ event, start: dayIndex(event.start), end: dayIndex(event.end.subtract({ milliseconds: 1 })) + 1 }))
            .filter(({ start, end }) => end > 0 && start < days.length)
            .map(({ event, start, end }) => ({ event, start: Number.max(0, start), end: Number.min(days.length, end), continuesBefore: start < 0, continuesAfter: end > days.length })),
    );
};

const arrangeTimes = (events: readonly CalendarEvent[], date: Temporal.PlainDate) => {
    const segments = assignLanes(
        events
            .map((event) => ({ event, isStart: event.start.toPlainDate().equals(date), isEnd: event.end.toPlainDate().equals(date) }))
            .filter(({ event, isStart, isEnd }) => isStart || (isEnd && minuteOfDay(event.end) > 0))
            .map(({ event, isStart, isEnd }) => ({ event, start: isStart ? minuteOfDay(event.start) : 0, end: isEnd ? minuteOfDay(event.end) : minutesPerDay, continuesBefore: !isStart })),
    );
    return [...Map.groupBy(segments, ({ group }) => group).values()].flatMap((overlapping) => {
        const laneCount = overlapping.reduce((count, { lane }) => Number.max(count, lane + 1), 1);
        return overlapping.map((segment) => ({ ...segment, laneCount }));
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Clock = Mount.makeStream('CalendarClock', {}, () => Stream.fromSchedule(Schedule.spaced('1 minute')).pipe(Stream.mapEffect(() => Effect.map(DateTime.now, (now) => Message.Ticked({ now })))));

const Measure = Mount.makeStream('CalendarMeasure', {}, (node: HTMLElement) => {
    const measureHeight = (part: string) => node.querySelector(`.part-${part}`)?.getBoundingClientRect().height ?? 0;
    return HtmlMount.size(node).pipe(
        Stream.map(({ height }) => {
            const laneHeight = measureHeight('CollectionCalendar-lane');
            return Message.Measured({ height, laneCount: laneHeight === 0 ? initialLaneCount : Number.max(1, Math.floor(measureHeight('CollectionCalendar-list') / laneHeight)) });
        }),
    );
});

const CalendarState = Html.component({
    name: 'CollectionCalendar',
    props: Schema.Struct({ view: Schema.optional(View), visibleMinutes: Schema.Finite, slotMinutes: Schema.Finite }),
    model: Schema.Struct({ view: View, now: Schema.DateTimeUtc, laneCount: Schema.Int, height: Schema.Finite, resize: Schema.NullOr(Resize) }),
    message: Message,
    events: Events,
}).make({
    init: ($) => {
        const now = DateTime.nowUnsafe();
        return { view: $.props.view ?? { period: 'week', date: now }, now, laneCount: initialLaneCount, height: 0, resize: null };
    },
    update: {
        Ticked: ($, { now }) => $.evolve({ now }),
        Measured: ($, { laneCount, height }) => $.evolve({ laneCount, height }),
        Resized: ($, { id, minutes }) => $.evolve({ resize: { id, minutes } }),
        CancelledResize: ($) => $.evolve({ resize: null }),
        ChangedView: ($, { view }) => $.evolve({ view }).emit(Events.ChangedView({ view })),
        ChangedRange: ($, { id, start, end }) => $.evolve({ resize: null }).emit(Events.ChangedRange({ id, start, end })),
        RequestedEvent: ($, { range }) => $.emit(Events.RequestedEvent({ range })),
    },
    parts: (p, { view, height, ...state }) => {
        const { visibleMinutes, slotMinutes } = p.props;
        return {
            ...state,
            view: p.props.view ?? view,
            toolbar: p.part('div', (toolbar) => toolbar.onMount(Clock())),
            grid: p.part('div', (grid) => grid.onMount(Measure())),
            viewButton: p.part('button', (button, next: typeof View.Type) => button.attr('type', 'button').on('click', Message.ChangedView({ view: next }))),
            slot: p.part(['button', 'div'], (element, range: typeof Range.Type) => element.on('click', Message.RequestedEvent({ range }))),
            resizeHandle: p.part('button', (button, { id, start, end }: typeof EventRange.Type) => {
                const snap = (offset: number) => (height === 0 ? 0 : Math.round(((offset / height) * visibleMinutes) / slotMinutes) * slotMinutes);
                const changeEnd = (minutes: number) => {
                    const next = DateTime.max(DateTime.add(start, { minutes: slotMinutes }), DateTime.add(end, { minutes }));
                    return Equal.equals(next, end) ? Message.CancelledResize() : Message.ChangedRange({ id, start, end: next });
                };
                return button
                    .attrs({ type: 'button', role: 'slider', 'aria-orientation': 'vertical', 'aria-valuemin': `${slotMinutes}`, 'aria-valuemax': `${minutesPerDay}`, 'aria-valuenow': `${Duration.toMinutes(DateTime.distance(start, end))}` })
                    .on(
                        'keydown',
                        HtmlKeyboard.shortcuts([
                            { key: 'ArrowDown', repeat: true, message: changeEnd(slotMinutes) },
                            { key: 'ArrowUp', repeat: true, message: changeEnd(-slotMinutes) },
                        ]),
                        { preventDefault: true },
                    )
                    .onMount(Move({ axis: 'block' }).pipe(Mount.map((event) => Move.Event.matchOrElse(event, { Moved: ({ offset }) => Message.Resized({ id, minutes: snap(offset.block) }), Ended: ({ offset }) => changeEnd(snap(offset.block)), Cancelled: () => Message.CancelledResize() }, () => Component.noop))));
            }),
        };
    },
});

const draw = <Item, Msg, R>(h: Localized<Msg>, { span, timeZone, view: controlledView, onView, hours = { start: 8, end: 18 }, slotDuration = '30 minutes', onSpan, onCreate }: CollectionCalendar<Item, Msg>, collection: Collection<Item, Msg, R>) => {
    const messages = texts(h.reads.locale);
    const locale = h.reads.locale ?? messages.locale;
    const format = Format.of(locale);
    const { calendar } = format.dateOptions();
    const firstDay = Locale.firstDayOf(locale);
    const slotMinutes = Number.max(1, Duration.toMinutes(slotDuration));
    const events = collection.rows.flatMap(({ id, item }) =>
        Array.fromNullishOr(span(item)).map((interval): CalendarEvent => {
            const start = toZoned(interval.start, timeZone, calendar);
            const last = interval.end === undefined ? start : toZoned(interval.end, timeZone, calendar);
            const end = Temporal.ZonedDateTime.compare(last, start) > 0 ? last : start.add(interval.allDay === true ? { days: 1 } : { minutes: slotMinutes });
            return { id, start, end, multiDay: interval.allDay === true || start.until(end).total('hours') >= 24 };
        }),
    );
    const [timedEvents, multiDayEvents] = Array.partition(events, (event) => (event.multiDay ? Result.fail(event) : Result.succeed(event)));
    const slotRange = (start: Temporal.ZonedDateTime) => ({ start: toUtc(start), end: toUtc(start.add({ minutes: slotMinutes })) });
    const { start: firstHour, end: lastHour } = timedEvents.reduce((visible, { start, end }) => {
        const sameDay = start.toPlainDate().equals(end.toPlainDate());
        return { start: Number.min(visible.start, sameDay ? start.hour : 0), end: Number.max(visible.end, sameDay ? Math.ceil(minuteOfDay(end) / 60) : 24) };
    }, hours);
    const visibleMinutes = (lastHour - firstHour) * 60;
    const toFraction = (minute: number) => `${(minute - firstHour * 60) / visibleMinutes}`;
    return CalendarState(h, {
        props: { view: controlledView, visibleMinutes, slotMinutes },
        onEmit: { ChangedView: ({ view }) => onView?.(view), ChangedRange: ({ id, start, end }) => onSpan?.({ id, start, end }), RequestedEvent: ({ range }) => onCreate?.(range) },
        view: ({ view, now, laneCount, resize, toolbar, grid, viewButton, slot, resizeHandle }) => {
            const { period } = view;
            const date = toZoned(view.date, timeZone, calendar).toPlainDate();
            const currentTime = toZoned(now, timeZone, calendar);
            const today = currentTime.toPlainDate();
            const weeks = listWeeks(date, period, firstDay);
            const days = weeks.flat();
            const drawViewButton = (part: string, nextPeriod: typeof Period.Type, nextDate: Temporal.PlainDate) => viewButton(Part(h.button.class(`part-${part}`), 'button', { variant: 'ghost', size: 's' }), { period: nextPeriod, date: toUtc(nextDate.toZonedDateTime(timeZone)) });
            const renderLabel = (label: string, text: string) => [h.span.attr('data-visually-hidden', '').children(label), h.span.attr('aria-hidden', 'true').children(text)];
            const formatDate = (value: Temporal.PlainDate) => format.date(value, dateFormat);
            const drawDateButton = (value: Temporal.PlainDate) =>
                drawViewButton('CollectionCalendar-date', 'day', value)
                    .attr('aria-current', value.equals(today) ? 'date' : undefined)
                    .children(renderLabel(formatDate(value), format.date(value, { day: 'numeric' })));
            const getAttributes = ({ end }: CalendarEvent) => ({ class: 'part-CollectionCalendar-event', 'data-past': Temporal.ZonedDateTime.compare(end, currentTime) < 0 ? '' : undefined });
            const drawDays = (visibleEvents: readonly CalendarEvent[], week: Array.NonEmptyReadonlyArray<Temporal.PlainDate>, weekIndex: number, availableLanes: number) => {
                const segments = arrangeDays(visibleEvents, week);
                const visibleLanes = segments.some(({ lane }) => lane >= availableLanes) ? availableLanes - 1 : availableLanes;
                return week.map((value, index) => {
                    const hiddenCount = segments.filter(({ start, end, lane }) => lane >= visibleLanes && start <= index && index < end).length;
                    return collection
                        .list(h.ol.class('part-CollectionCalendar-list'), formatIsoDate(value))
                        .attr('aria-label', formatDate(value))
                        .children(
                            segments
                                .filter(({ start, lane }) => start === index && lane < visibleLanes)
                                .map(({ event, start, end, lane, continuesBefore, continuesAfter }) => {
                                    const isRepeated = continuesBefore && weekIndex > 0;
                                    const element = h.li
                                        .key(isRepeated ? `${event.id}-${weekIndex}` : event.id)
                                        .attrs({ ...getAttributes(event), 'data-continues-before': continuesBefore ? '' : undefined, 'data-continues-after': continuesAfter ? '' : undefined })
                                        .style({ '--lane': `${lane}`, '--day-count': `${end - start}` });
                                    return (isRepeated ? element.attr('aria-hidden', 'true') : collection.row(element, event.id)).children(
                                        isRepeated ? undefined : collection.controls(event.id),
                                        collection.item(event.id),
                                        event.multiDay ? undefined : h.span.key('time').class('part-CollectionCalendar-time').children(format.date(event.start.toPlainTime(), timeFormat)),
                                    );
                                }),
                            hiddenCount === 0
                                ? undefined
                                : h.li
                                      .key('more')
                                      .class('part-CollectionCalendar-more')
                                      .style({ '--lane': `${visibleLanes}` })
                                      .children(drawViewButton('CollectionCalendar-count', 'day', value).children(renderLabel(messages.moreEvents({ count: hiddenCount, date: formatDate(value) }), `+${format.number(hiddenCount)}`))),
                        );
                });
            };
            const drawMonth = () =>
                weeks.flatMap((week, weekIndex) =>
                    Array.zipWith(week, drawDays(events, week, weekIndex, laneCount), (value, list) =>
                        h.div
                            .key(formatIsoDate(value))
                            .attrs({ class: 'part-CollectionCalendar-day', 'data-outside-month': value.month === date.month ? undefined : '' })
                            .children(drawDateButton(value), list),
                    ),
                );
            const drawSlots = (value: Temporal.PlainDate) =>
                Array.makeBy(Math.ceil(visibleMinutes / slotMinutes), (index) => {
                    const minute = firstHour * 60 + index * slotMinutes;
                    const start = value.toZonedDateTime(timeZone).with({ hour: Math.floor(minute / 60), minute: minute % 60 });
                    const element = h.div
                        .key(`${index}`)
                        .attrs({ class: 'part-CollectionCalendar-slot', 'aria-hidden': 'true', 'data-hour': minute % 60 === 0 ? '' : undefined })
                        .style({ '--start': toFraction(minute), '--end': toFraction(minute + slotMinutes) });
                    const zone = collection.list(element, start.toString({ smallestUnit: 'minute', calendarName: 'never' }));
                    return onCreate === undefined ? zone : slot(zone, slotRange(start));
                });
            const drawTimes = (value: Temporal.PlainDate) =>
                arrangeTimes(timedEvents, value).map(({ event, start, end, lane, laneCount: eventLanes, continuesBefore }) => {
                    const change = resize?.id === event.id ? resize.minutes : 0;
                    const endTime = event.end.add({ minutes: change }).toPlainTime();
                    const element = h.li
                        .key(event.id)
                        .attrs(getAttributes(event))
                        .style({ '--start': toFraction(start), '--end': toFraction(Number.max(start + slotMinutes, end + change)), '--lane': `${lane}`, '--lane-count': `${eventLanes}` });
                    const time = h.span
                        .key('time')
                        .attrs({ class: 'part-CollectionCalendar-time', 'data-visually-hidden': end + change - start < twoLineMinutes ? '' : undefined })
                        .children(format.dateRange(event.start.toPlainTime(), endTime, timeFormat));
                    const handle = h.button.key('end').attrs({ class: 'part-CollectionCalendar-resize-handle', 'aria-label': messages.endTime, 'aria-valuetext': format.date(endTime, timeFormat) });
                    return continuesBefore
                        ? element.attr('aria-hidden', 'true').children(collection.item(event.id), time)
                        : collection.row(element, event.id).children(collection.controls(event.id), collection.item(event.id), time, onSpan === undefined ? undefined : resizeHandle(handle, { id: event.id, start: toUtc(event.start), end: toUtc(event.end) }));
                });
            const drawWeek = () => [
                h.span.key('all-day').class('part-CollectionCalendar-weekday').children(messages.allDay),
                Array.zipWith(days, drawDays(multiDayEvents, weeks[0] ?? Array.of(date), 0, Infinity), (value, list) =>
                    h.div
                        .key(`all-day-${formatIsoDate(value)}`)
                        .class('part-CollectionCalendar-day')
                        .children(list.attr('aria-label', format.list([messages.allDay, formatDate(value)], { type: 'unit' }))),
                ),
                grid(h.div.key('hours').attrs({ class: 'part-CollectionCalendar-hours', 'aria-hidden': 'true' })).children(
                    Array.makeBy(lastHour - firstHour, (index) =>
                        h.span
                            .key(`${index}`)
                            .style({ '--start': toFraction((firstHour + index) * 60) })
                            .children(format.date(new Temporal.PlainTime(firstHour + index), { hour: 'numeric' })),
                    ),
                ),
                days.map((value) =>
                    h.div
                        .key(formatIsoDate(value))
                        .class('part-CollectionCalendar-column')
                        .children(
                            drawSlots(value),
                            h.ol
                                .key('events')
                                .attrs({ class: 'part-CollectionCalendar-list', 'aria-label': formatDate(value) })
                                .children(drawTimes(value)),
                            value.equals(today) && Number.between(minuteOfDay(currentTime), { minimum: firstHour * 60, maximum: lastHour * 60 })
                                ? h.div
                                      .key('now')
                                      .class('part-CollectionCalendar-now')
                                      .style({ '--start': toFraction(minuteOfDay(currentTime)) })
                                : undefined,
                        ),
                ),
            ];
            const weekdays = (weeks[0] ?? []).map((value) =>
                h.div
                    .key(`weekday-${value.dayOfWeek}`)
                    .class('part-CollectionCalendar-weekday')
                    .children(h.span.attr('aria-hidden', 'true').children(format.date(value, { weekday: 'short' })), period === 'month' ? undefined : drawDateButton(value)),
            );
            const table = h.div
                .key(period)
                .attrs({ class: 'part-CollectionCalendar-grid', 'data-period': period })
                .style({ '--day-count': `${days.length / weeks.length}`, '--hour-count': `${lastHour - firstHour}` });
            const openingTime = date.toZonedDateTime({ timeZone, plainTime: new Temporal.PlainTime(hours.start) });
            return collection.root(h.div.attrs({ class: 'part-CollectionCalendar-root', role: 'group' })).children(
                toolbar(h.div.key('toolbar').class('part-CollectionCalendar-toolbar')).children(
                    drawViewButton('CollectionCalendar-previous', period, date.subtract(periodDurations[period])).attr('aria-label', messages.previous),
                    drawViewButton('CollectionCalendar-today', period, today).children(messages.today),
                    drawViewButton('CollectionCalendar-next', period, date.add(periodDurations[period])).attr('aria-label', messages.next),
                    h.div
                        .attrs({ class: 'part-CollectionCalendar-title', 'aria-live': 'polite' })
                        .children(period === 'week' ? UndefinedOr.match(days.at(-1), { onUndefined: () => undefined, onDefined: (lastDay) => format.dateRange(days[0] ?? date, lastDay, titleFormats.week) }) : format.date(date, titleFormats[period])),
                    Part(h.div.attrs({ role: 'group', 'aria-label': messages.period }), 'group').children(
                        Period.literals.map((option) =>
                            drawViewButton('CollectionCalendar-period', option, date)
                                .key(option)
                                .attr('aria-pressed', `${option === period}`)
                                .children(messages[option]),
                        ),
                    ),
                    onCreate === undefined ? undefined : slot(Part(h.button.attrs({ type: 'button', class: 'part-CollectionCalendar-create' }), 'button', { size: 's' }), slotRange(openingTime)).children(messages.newEvent),
                ),
                period === 'month' ? grid(table).children(h.span.attrs({ class: 'part-CollectionCalendar-lane', 'aria-hidden': 'true' }), weekdays, drawMonth()) : table.children(h.span.attr('aria-hidden', 'true'), weekdays, ...drawWeek()),
            );
        },
    });
};

const CollectionCalendar = Object.assign(<Item, Msg, R = never>(options: CollectionCalendar<Item, Msg>) => ({ labelList: labelTarget, draw: (h: Localized<Msg>, collection: Collection<Item, Msg, R>) => draw(h, options, collection) }), { View, moveSpan });

// --- [EXPORTS] -------------------------------------------------------------------------

export { CollectionCalendar };
