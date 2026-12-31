import { Collection } from '@rasm/web-ui/collection';
import { CollectionCalendar } from '@rasm/web-ui/collections/calendar';
import { Localized } from '@rasm/web-ui/localized';
import { DateTime, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Meeting = Schema.Struct({ id: Schema.String, title: Schema.String, start: Schema.DateTimeUtcFromString, end: Schema.optionalKey(Schema.DateTimeUtcFromString), allDay: Schema.optionalKey(Schema.Boolean) });
const Message = UiSchema.TaggedEnum({ ChangedView: { view: CollectionCalendar.View }, ChangedEnd: { id: Schema.String, end: Schema.DateTimeUtc }, RequestedMeeting: { start: Schema.DateTimeUtc, end: Schema.DateTimeUtc }, Opened: { title: Schema.String }, Moved: { id: Schema.String, start: Schema.DateTimeUtc } });
const Props = Schema.Struct({ meetings: Schema.Array(Schema.toType(Meeting)), period: CollectionCalendar.View.fields.period, movable: Schema.optional(Schema.Boolean) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeMeetings = Schema.decodeSync(Schema.Array(Meeting));

// --- [FIXTURES] ------------------------------------------------------------------------

const meetings = decodeMeetings([
    { id: 'review', title: 'Review', start: '2026-12-22T09:00:00Z', end: '2026-12-22T10:30:00Z' },
    { id: 'call', title: 'Call', start: '2026-12-22T09:30:00Z', end: '2026-12-22T10:00:00Z' },
    { id: 'lunch', title: 'Lunch', start: '2026-12-22T11:00:00Z' },
    { id: 'visit', title: 'Site visit', start: '2026-12-25T23:00:00Z', end: '2026-12-28T23:00:00Z', allDay: true },
    { id: 'train', title: 'Early train', start: '2026-12-24T05:10:00Z', end: '2026-12-24T06:00:00Z' },
]);

const crowded = [...meetings, ...decodeMeetings(['One', 'Two', 'Three', 'Four', 'Five', 'Six'].map((title) => ({ id: title, title, start: '2026-12-10T10:00:00Z' })))];

const long = decodeMeetings([
    { id: 'workshop', title: 'Workshop', start: '2026-12-22T09:00:00Z', end: '2026-12-22T11:00:00Z' },
    { id: 'fair', title: 'Fair', start: '2026-12-07T23:00:00Z', end: '2026-12-10T23:00:00Z', allDay: true },
]);

const Meetings = Collection.of(Meeting, { key: 'id', title: 'title' });

const Schedule = Html.component({ name: 'Schedule', props: Props, model: Schema.Struct({ view: CollectionCalendar.View, status: Schema.String }), message: Message, reads: Localized.reads }).make({
    init: ({ props: { period } }) => ({ view: { period, date: DateTime.makeUnsafe('2026-12-22T12:00:00Z') }, status: '' }),
    update: {
        ChangedView: ($, { view }) => $.set({ view, status: `${view.period} ${DateTime.formatIso(view.date)}` }),
        ChangedEnd: ($, { id, end }) => $.evolve({ status: `${id} until ${DateTime.formatIso(end)}` }),
        RequestedMeeting: ($, { start, end }) => $.evolve({ status: `new ${DateTime.formatIso(start)} ${DateTime.formatIso(end)}` }),
        Opened: ($, { title }) => $.evolve({ status: title }),
        Moved: ($, { id, start }) => $.evolve({ status: `${id} moved to ${DateTime.formatIso(start)}` }),
    },
    view: (h, { view, status }) =>
        h.div.style({ display: 'grid', gridTemplateRows: 'minmax(0, 1fr) auto', blockSize: '100%' }).children(
            Meetings(h, {
                label: 'Schedule',
                items: h.props.meetings,
                itemAction: ({ title }) => ({ message: Message.Opened({ title }) }),
                ...(h.props.movable === true && {
                    onMove: ({ ids: [id = ''], list }: { readonly ids: readonly string[]; readonly list: string }) => {
                        const meeting = h.props.meetings.find((other) => other.id === id) ?? { start: view.date };
                        return Message.Moved({ id, start: CollectionCalendar.moveSpan(meeting, list, 'Europe/Berlin').start });
                    },
                }),
                layout: CollectionCalendar({ span: ({ start, end, allDay }) => ({ start, end, allDay }), timeZone: 'Europe/Berlin', view, onView: (next) => Message.ChangedView({ view: next }), onSpan: ({ id, end }) => Message.ChangedEnd({ id, end }), onCreate: Message.RequestedMeeting }),
            }),
            h.output.attr('aria-label', 'Status').children(status),
        ),
});

const SchedulePage = Html.component({ name: 'SchedulePage', props: Schema.Struct({ ...Props.fields, locale: Schema.optional(Schema.String), width: Schema.optional(Schema.Finite) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { locale = 'en', width = 1000, ...props } = h.props;
        return Localized(h, {
            props: { locale: new Intl.Locale(locale) },
            view: (region) =>
                h.div
                    .attrs(region)
                    .style({ inlineSize: `${width}px`, blockSize: '800px' })
                    .children(Schedule(h, { props })),
        });
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const CalendarCases = Case.make(SchedulePage, {
    week: { props: { meetings, period: 'week' as const } },
    weekPersian: { props: { meetings, period: 'week' as const, locale: 'fa' } },
    weekWithoutMeetings: { props: { meetings: [], period: 'week' as const } },
    day: { props: { meetings, period: 'day' as const, width: 480 } },
    month: { props: { meetings: crowded, period: 'month' as const } },
    monthPersian: { props: { meetings: crowded, period: 'month' as const, locale: 'fa' } },
    monthMovable: { props: { meetings, period: 'month' as const, movable: true } },
    monthMovableLong: { props: { meetings: long, period: 'month' as const, movable: true } },
    weekMovableLong: { props: { meetings: long, period: 'week' as const, movable: true } },
    weekMovable: { props: { meetings, period: 'week' as const, movable: true } },
    weekMovablePersian: { props: { meetings, period: 'week' as const, movable: true, locale: 'fa' } },
    monthBritish: { props: { meetings, period: 'month' as const, locale: 'en-GB' } },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CalendarCases };
