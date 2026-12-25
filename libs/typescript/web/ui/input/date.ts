import { Digits } from '@rasm/intl/digits';
import { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { Array, DateTime, Duration, Effect, Function, Option, Predicate, Record, Result, Schema, SchemaGetter, Struct } from 'effect';
import { Command, Component, Mount, UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Calendar, Popover, RangeCalendar, TimeOfDay, timeOfDayParts } from 'effect/ui/kit';
import { CalendarDays, ChevronLeft, ChevronRight } from 'lucide';
import { decorate } from '#/decorate';
import { Icon } from '#/display/icon';
import { InputField } from '#/input/field';
import { InputTime } from '#/input/time';
import { LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate(
    'en',
    {
        start: 'Start',
        end: 'End',
        time: 'Time',
        startTime: 'Start time',
        endTime: 'End time',
        open: 'Open calendar',
        previous: 'Previous month',
        next: 'Next month',
        clear: 'Clear',
        unreadable: (pattern: string) => `Write the date as ${pattern}`,
        earliest: (day: string) => `Choose ${day} or later`,
        latest: (day: string) => `Choose ${day} or earlier`,
        unavailable: 'Not available',
    },
    {
        ar: {
            start: 'البداية',
            end: 'النهاية',
            time: 'الوقت',
            startTime: 'وقت البداية',
            endTime: 'وقت النهاية',
            open: 'افتح التقويم',
            previous: 'الشهر السابق',
            next: 'الشهر التالي',
            clear: 'مسح',
            unreadable: (pattern) => `اكتب التاريخ بالشكل ${pattern}`,
            earliest: (day) => `اختر ${day} أو بعده`,
            latest: (day) => `اختر ${day} أو قبله`,
            unavailable: 'غير متاح',
        },
        fa: {
            start: 'شروع',
            end: 'پایان',
            time: 'ساعت',
            startTime: 'ساعت شروع',
            endTime: 'ساعت پایان',
            open: 'باز کردن تقویم',
            previous: 'ماه قبل',
            next: 'ماه بعد',
            clear: 'پاک کردن',
            unreadable: (pattern) => `تاریخ را به شکل ${pattern} بنویسید`,
            earliest: (day) => `${day} یا پس از آن را انتخاب کنید`,
            latest: (day) => `${day} یا پیش از آن را انتخاب کنید`,
            unavailable: 'در دسترس نیست',
        },
    },
);

const numericDate = { year: 'numeric', month: '2-digit', day: '2-digit', timeZone: 'UTC' } as const;

const dateUnits = ['year', 'month', 'day'] as const;

const epoch = DateTime.makeUnsafe(0);

const averageDays = { year: 365.2425, month: 30.436875, day: 1 } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Availability = (day: DateTime.Utc) => boolean | string;

type Period = { readonly start: DateTime.DateTime; readonly end: DateTime.DateTime };

const fromView = <A>(is: (value: unknown) => value is A) => Schema.declare(is).pipe(Schema.encodeTo(Schema.Null, { decode: SchemaGetter.forbidden(() => 'the days a person may pick come from the view'), encode: SchemaGetter.succeed(null) }));

const isAvailability = (value: unknown): value is Availability => Predicate.isFunction(value);

const Messages = UiSchema.TaggedEnum({
    Typed: { index: Schema.Int, text: Schema.String },
    CommittedText: { index: Schema.Int },
    RequestedOpen: {},
    ReceivedToday: { today: Schema.DateTimeUtc },
    RequestedClose: {},
    RequestedMonth: { month: Schema.DateTimeUtc },
    ChangedFirstNight: { firstNight: Schema.NullOr(Schema.DateTimeUtc) },
    Picked: { days: Schema.Array(Schema.DateTimeUtc) },
});

const Events = UiSchema.TaggedEnum({ Picked: { days: Schema.Array(Schema.DateTimeUtc) } });

interface Common<Msg, R> extends Omit<InputField<never, Msg, R>, 'value' | 'onUpdate' | 'onCommit'> {
    readonly precision?: 'day' | 'minute' | 'second' | undefined;
    readonly minimum?: DateTime.DateTime | undefined;
    readonly maximum?: DateTime.DateTime | undefined;
    readonly unavailable?: Availability | undefined;
    readonly renderDay?: ((day: DateTime.Utc) => View.Input<Msg, R>) | undefined;
    readonly timeZone?: DateTime.TimeZone | undefined;
}

type Presets<Value> = Record.ReadonlyRecord<string, (today: DateTime.Utc) => Value>;

type Options<Msg, R> = Common<Msg, R> &
    (
        | { readonly range?: false | undefined; readonly nights?: undefined; readonly value: DateTime.DateTime | null; readonly presets?: Presets<DateTime.DateTime> | undefined; readonly onUpdate?: ((value: DateTime.Utc) => Msg) | undefined; readonly onCommit?: ((value: DateTime.Utc) => Msg) | undefined }
        | {
              readonly range: true;
              readonly nights?: boolean | undefined;
              readonly value: Period | null;
              readonly presets?: Presets<Period> | undefined;
              readonly onUpdate?: ((value: { readonly start: DateTime.Utc; readonly end: DateTime.Utc }) => Msg) | undefined;
              readonly onCommit?: ((value: { readonly start: DateTime.Utc; readonly end: DateTime.Utc }) => Msg) | undefined;
          }
    );

// --- [READING] -------------------------------------------------------------------------

const englishFormat = Format.of(new Intl.Locale('en'));

const resolveCalendar = (locale: Intl.Locale) => (Format.of(locale).dateOptions().calendar === 'persian' ? 'persian' : 'gregory');

const isDateUnit = (type: string): type is (typeof dateUnits)[number] => dateUnits.some((unit) => unit === type);

const readDateParts = (day: DateTime.Utc, calendar: string) => {
    const numbers = Record.fromEntries(englishFormat.dateParts(day, { ...numericDate, calendar }).map(({ type, value }) => [type, Number(value)]));
    return Record.fromIterableWith(dateUnits, (unit) => [unit, numbers[unit] ?? 0]);
};

const describePattern = (locale: Intl.Locale): string =>
    Format.of(locale)
        .dateParts(epoch, { ...numericDate, calendar: resolveCalendar(locale) })
        .map(({ type, value }) => (isDateUnit(type) ? Option.getOrElse(Format.of(locale).displayName(type, 'dateTimeField'), () => type) : value))
        .join('');

const parseDate = (text: string, locale: Intl.Locale): Option.Option<DateTime.Utc> => {
    const calendar = resolveCalendar(locale);
    const numbers = Digits.fold(text).match(/\d+/gv) ?? [];
    const order =
        numbers[0]?.length === 4
            ? dateUnits
            : Format.of(locale)
                  .dateParts(epoch, { ...numericDate, calendar })
                  .flatMap(({ type }) => (isDateUnit(type) ? [type] : []));
    const partsByUnit = Record.fromEntries(Array.zip(order, numbers));
    const expected = Record.fromIterableWith(dateUnits, (unit) => [unit, Number(partsByUnit[unit])]);
    const epochParts = readDateParts(epoch, calendar);
    const estimatedDays = dateUnits.reduce((days, unit) => days + ((expected[unit] ?? 0) - (epochParts[unit] ?? 0)) * averageDays[unit], 0);
    return numbers.length === dateUnits.length && partsByUnit['year']?.length === 4
        ? Array.findFirst(
              Array.makeBy(15, (index) => DateTime.add(epoch, { days: Math.round(estimatedDays) + index - 7 })),
              (candidate) => Record.every(readDateParts(candidate, calendar), (number, unit) => number === expected[unit]),
          )
        : Option.none();
};

// --- [INSTANTS] ------------------------------------------------------------------------

const toZoned = (instant: DateTime.DateTime, timeZone: DateTime.TimeZone | undefined): DateTime.Zoned => (DateTime.isZoned(instant) && timeZone === undefined ? instant : DateTime.setZone(instant, timeZone ?? DateTime.zoneMakeOffset(0)));

const replaceParts = (instant: DateTime.Zoned, parts: Partial<DateTime.DateTime.Parts>): DateTime.Utc => DateTime.toUtc(DateTime.makeZonedUnsafe({ ...Struct.omit(DateTime.toParts(instant), ['weekDay']), ...parts }, { timeZone: instant.zone, adjustForTimeZone: true }));

const toTimeOfDay = (instant: DateTime.Zoned): TimeOfDay => {
    const [hour, minute, second] = (['hour', 'minute', 'second'] as const).map((unit) => `${DateTime.toParts(instant)[unit]}`.padStart(2, '0'));
    return TimeOfDay.make([hour, minute, ...(second === '00' ? [] : [second])].join(':'));
};

// --- [ENTRY] ---------------------------------------------------------------------------

const ReadToday = Command.make('InputDateToday', { args: { timeZone: Schema.optional(Schema.TimeZone) } }, ({ timeZone }) => Effect.map(DateTime.now, (now) => Messages.ReceivedToday({ today: DateTime.removeTime(DateTime.setZone(now, timeZone ?? DateTime.zoneMakeLocal())) })));

const nextFrame = Effect.callback<void>((resume) => {
    const frame = requestAnimationFrame(() => resume(Effect.void));
    return Effect.sync(() => cancelAnimationFrame(frame));
});

const FocusSelectedDay = Mount.make('InputDateFocusSelectedDay', {}, (popup: HTMLElement) =>
    nextFrame.pipe(
        Effect.andThen(
            Effect.sync(() => {
                const day = popup.querySelector<HTMLElement>('[role="grid"] [tabindex="0"]');
                day?.focus();
                return day === null || day.matches(':focus');
            }),
        ),
        Effect.repeat({ until: (isFocused) => isFocused }),
        Effect.as(Component.noop),
    ),
);

const replaceAt = <A>(values: readonly A[], position: number, value: A): readonly A[] => values.map((current, index) => (index === position ? value : current));

const DatePickerProps = Schema.Struct({
    days: Schema.Array(Schema.DateTimeUtc),
    range: Schema.Boolean,
    nights: Schema.Boolean,
    minimum: Schema.optional(Schema.DateTimeUtc),
    maximum: Schema.optional(Schema.DateTimeUtc),
    timeZone: Schema.optional(Schema.TimeZone),
    unavailable: Schema.optional(fromView(isAvailability)),
    disabled: Schema.Boolean,
    readOnly: Schema.Boolean,
});

const DatePickerModel = Schema.Struct({
    open: Schema.Boolean,
    month: Schema.DateTimeUtc,
    today: Schema.DateTimeUtc,
    drafts: Schema.Array(Schema.NullOr(Schema.String)),
    invalidInputs: Schema.Array(Schema.Int),
    partialDates: Schema.DateTimeUtc.pipe(Schema.NullOr, Schema.Array, Schema.NullOr),
    firstNight: Schema.NullOr(Schema.DateTimeUtc),
});

const listDays = (start: DateTime.Utc, end: DateTime.Utc) => Array.makeBy(Math.round(Duration.toDays(DateTime.distance(start, end))), (index) => DateTime.add(start, { days: index }));

const findRejection = ({ nights, minimum, maximum, unavailable = Function.constFalse }: typeof DatePickerProps.Type, selectedDays: readonly DateTime.Utc[], locale: Intl.Locale): string | undefined => {
    const labels = texts(locale);
    const describeDay = (day: DateTime.Utc) => Format.of(locale).date(day, { ...numericDate, calendar: resolveCalendar(locale) });
    const [start, end] = selectedDays;
    const stayNights = start === undefined || end === undefined ? [] : listDays(start, end);
    return [
        ...selectedDays.flatMap((day) => [minimum !== undefined && DateTime.isLessThan(day, minimum) && labels.earliest(describeDay(minimum)), maximum !== undefined && DateTime.isGreaterThan(day, maximum) && labels.latest(describeDay(maximum))]),
        ...(nights ? stayNights : selectedDays).map((day) => unavailable(day)).map((reason) => (reason === true ? labels.unavailable : reason)),
    ].find(Predicate.isString);
};

const readDraft = (props: typeof DatePickerProps.Type, { drafts, partialDates }: Pick<typeof DatePickerModel.Type, 'drafts' | 'partialDates'>, index: number, locale: Intl.Locale): Result.Result<readonly (DateTime.Utc | null)[], string> => {
    const text = drafts[index]?.trim() ?? '';
    const dates = partialDates ?? Array.makeBy(props.range ? 2 : 1, (position) => props.days[position] ?? null);
    return text === ''
        ? Result.succeed(replaceAt(dates, index, null))
        : Result.fromOption(parseDate(text, locale), () => texts(locale).unreadable(describePattern(locale))).pipe(
              Result.flatMap((day) => {
                  const nextDates = replaceAt(dates, index, day);
                  const rejection = findRejection(props, Array.sort(nextDates.filter(Predicate.isNotNull), DateTime.Order), locale);
                  return rejection === undefined ? Result.succeed(nextDates) : Result.fail(rejection);
              }),
          );
};

const DatePicker = Html.component({ name: 'InputDate', props: DatePickerProps, model: DatePickerModel, message: Messages, events: Events, reads: { locale: { provider: LocaleProvider, optional: true } }, restore: false }).make({
    init: () => ({ open: false, month: epoch, today: epoch, drafts: [null, null], invalidInputs: [], partialDates: null, firstNight: null }),
    update: {
        Typed: ($, { index, text }) => $.evolve({ drafts: replaceAt($.model.drafts, index, text), invalidInputs: $.model.invalidInputs.filter((invalidIndex) => invalidIndex !== index) }),
        CommittedText: ($, { index }) =>
            Predicate.isString($.model.drafts[index])
                ? Result.match(readDraft($.props, $.model, index, $.reads.locale ?? texts($.reads.locale).locale), {
                      onFailure: () => $.evolve({ invalidInputs: Array.dedupe([...$.model.invalidInputs, index]) }),
                      onSuccess: (dates) => {
                          const selectedDays = Array.sort(dates.filter(Predicate.isNotNull), DateTime.Order);
                          const isComplete = selectedDays.length === 0 || selectedDays.length === dates.length;
                          const nextModel = $.evolve({ drafts: replaceAt($.model.drafts, index, null), partialDates: isComplete ? null : dates, month: selectedDays[0] ?? $.model.month });
                          return isComplete && !Array.makeEquivalence(DateTime.Equivalence)(selectedDays, $.props.days) ? nextModel.emit(Events.Picked({ days: selectedDays })) : nextModel;
                      },
                  })
                : $.model,
        RequestedOpen: ($) => ($.props.disabled || $.props.readOnly ? $.model : $.run(ReadToday.make({ timeZone: $.props.timeZone }))),
        ReceivedToday: ($, { today }) => $.evolve({ open: true, today, month: $.props.days[0] ?? today }),
        RequestedClose: ($) => $.evolve({ open: false }),
        RequestedMonth: ($, { month }) => $.evolve({ month }),
        ChangedFirstNight: ($, { firstNight }) => $.evolve({ firstNight }),
        Picked: ($, { days }) => $.evolve({ open: false, drafts: [null, null], invalidInputs: [], partialDates: null, firstNight: null }).emit(Events.Picked({ days })),
    },
    parts: (p, { open, month, today, drafts, invalidInputs, partialDates, firstNight }) => {
        const { days, range, nights, minimum, maximum, unavailable = Function.constFalse, disabled, readOnly } = p.props;
        const labels = texts(p.reads.locale);
        const { locale = labels.locale } = p.reads;
        const calendar = resolveCalendar(locale);
        const dates = partialDates ?? Array.makeBy(range ? 2 : 1, (index) => days[index] ?? null);
        const earliestDay = DateTime.add(DateTime.removeTime(month), { days: -75 });
        const latestDay = DateTime.add(earliestDay, { days: 150 });
        const nearbyDays = open ? listDays(DateTime.min(earliestDay, firstNight ?? earliestDay), DateTime.max(latestDay, firstNight ?? latestDay)) : [];
        const takenDays = nearbyDays.filter((day) => unavailable(day) !== false);
        const unavailableDays = firstNight === null ? takenDays : nearbyDays.filter((day) => takenDays.some((night) => DateTime.Equivalence(night, day) || (DateTime.isGreaterThanOrEqualTo(night, DateTime.min(firstNight, day)) && DateTime.isLessThan(night, DateTime.max(firstNight, day)))));
        const calendarProps = { month, today, min: minimum, max: maximum, unavailable: unavailableDays, locale: locale.toString(), calendar, disabled, readOnly } as const;
        const isCheckoutDay = (anchor: DateTime.Utc, day: DateTime.Utc) => unavailable(day) !== false && DateTime.isGreaterThan(day, anchor) && listDays(anchor, day).every((night) => unavailable(night) === false);
        const input = p.part('input', (b, index: number) => {
            const day = dates[index] ?? null;
            const formattedDate = day === null ? '' : Format.of(locale).date(day, { ...numericDate, calendar });
            return b
                .attrs({ type: 'text', autocomplete: 'off', spellcheck: 'false', 'aria-invalid': invalidInputs.includes(index) ? 'true' : undefined })
                .value(drafts[index] ?? formattedDate)
                .on('input', ({ value }) => Messages.Typed({ index, text: value }))
                .on('blur', () => Messages.CommittedText({ index }))
                .on('keydown', ({ key, alt, composing }) => {
                    const openRequest = key === 'ArrowDown' && alt ? Messages.RequestedOpen() : undefined;
                    return key === 'Enter' && !composing ? Messages.CommittedText({ index }) : openRequest;
                });
        });
        const selectDays = p.part('button', (b, selectedDays: readonly DateTime.Utc[]) => b.attr('type', 'button').on('click', () => Messages.Picked({ days: selectedDays })));
        const buildParts = (popover: Component.Headless.Parts<typeof Popover>, { months, weekdays, dayNumber, root, previous, next, weekday }: Component.Headless.Parts<typeof Calendar>, anchor: DateTime.Utc | null) => {
            const selectNight = p.part('button', (b, date: DateTime.Utc) => {
                const isCheckout = anchor !== null && nights && isCheckoutDay(anchor, date);
                const stayStart = nights && anchor === null && unavailable(date) === false ? Messages.ChangedFirstNight({ firstNight: date }) : undefined;
                return b
                    .attrs(isCheckout ? { 'data-checkout': '', 'aria-disabled': undefined } : {})
                    .on('click', () => (isCheckout ? Messages.Picked({ days: [anchor, date] }) : stayStart))
                    .on('keydown', ({ key }) => (key === 'Escape' && firstNight !== null ? Messages.ChangedFirstNight({ firstNight: null }) : undefined));
            });
            const weekdayNames = weekdays.map(({ short, long }, column) => {
                const date = months[0].weeks[0]?.[column];
                return { long, short: short === long && date !== undefined ? DateTime.formatUtc(date, { locale: locale.toString(), weekday: 'narrow' }) : short };
            });
            return {
                labels,
                today,
                input,
                selectDays,
                errors: Array.dedupe(invalidInputs.flatMap((index) => Result.match(readDraft(p.props, { drafts, partialDates }, index, locale), { onFailure: (reason) => [reason], onSuccess: () => [] }))),
                popover: decorate({ ...popover, popup: p.part(popover.popup, (b) => b.onMount(FocusSelectedDay())) }, 'Popover'),
                calendar: decorate({ months, weekdays: weekdayNames, dayNumber, root, previous, next, weekday }, 'Calendar'),
                selectNight,
                triggerId: p.id('trigger'),
                describeUnavailable: (date: DateTime.Utc) => [unavailable(date)].find(Predicate.isString),
            };
        };
        return p.child(Popover, {
            props: { open, align: 'end', initialFocus: false },
            onEmit: { RequestedOpen: () => Messages.RequestedOpen(), RequestedClose: () => Messages.RequestedClose(), Settled: () => undefined },
            parts: (popover) =>
                range
                    ? p.child(RangeCalendar, {
                          props: { ...calendarProps, value: Option.getOrNull(Option.all({ start: Option.fromNullishOr(dates[0]), end: Option.fromNullishOr(dates[1]) })) },
                          onEmit: { Picked: ({ start, end }) => Messages.Picked({ days: [start, end] }), RequestedMonth: ({ month: requestedMonth }) => Messages.RequestedMonth({ month: requestedMonth }) },
                          parts: (calendars) => buildParts(popover, calendars, calendars.anchor),
                      })
                    : p.child(Calendar, {
                          props: { ...calendarProps, value: dates[0] ?? null },
                          onEmit: { Picked: ({ date }) => Messages.Picked({ days: [date] }), RequestedMonth: ({ month: requestedMonth }) => Messages.RequestedMonth({ month: requestedMonth }) },
                          parts: (calendars) => buildParts(popover, calendars, null),
                      }),
        });
    },
});

// --- [DRAWING] -------------------------------------------------------------------------

const listInstants = (value: DateTime.DateTime | Period): readonly DateTime.DateTime[] => (DateTime.isDateTime(value) ? [value] : [value.start, value.end]);

const notify = <Msg, R>(options: Options<Msg, R>, [start, end]: readonly DateTime.Utc[]): Msg | undefined => {
    const toMessage = (period: { readonly start: DateTime.Utc; readonly end: DateTime.Utc }) => (options.range === true ? (options.onCommit ?? options.onUpdate)?.(period) : (options.onCommit ?? options.onUpdate)?.(period.start));
    return start === undefined ? options.onClear : toMessage({ start, end: end ?? start });
};

const InputDate = <Msg, R = never>(h: Html.H<Msg>, options: Options<Msg, R>) => {
    const { precision = 'day', range = false, nights = false, minimum, maximum, unavailable, renderDay, timeZone, presets, value, onClear, onUpdate: _onUpdate, onCommit: _onCommit, ...frame } = options;
    const presetsByLabel: Presets<DateTime.DateTime | Period> = presets ?? {};
    const instants = (value === null ? [] : listInstants(value)).map((instant) => toZoned(instant, timeZone));
    const hasTime = precision !== 'day';
    const toDay = (instant: DateTime.DateTime | undefined) => (instant === undefined ? undefined : DateTime.removeTime(toZoned(instant, timeZone)));
    return DatePicker(h, {
        key: frame.key,
        props: { days: instants.map(DateTime.removeTime), range, nights, minimum: toDay(minimum), maximum: toDay(maximum), timeZone, unavailable, disabled: frame.disabled !== undefined && frame.disabled !== false, readOnly: frame.busy === true },
        onEmit: {
            Picked: ({ days }) =>
                notify(
                    options,
                    days.map((day, index) => replaceParts(instants[index] ?? toZoned(epoch, timeZone), { ...Struct.pick(DateTime.toPartsUtc(day), ['year', 'month', 'day']), ...(instants[index] === undefined && { hour: 0, minute: 0, second: 0, millisecond: 0 }) })),
                ),
        },
        view: ({ labels, today, input, selectDays, errors, popover, calendar, selectNight, triggerId, describeUnavailable }) =>
            InputField(h, { ...frame, errors: [...(frame.errors ?? []), ...errors], labelElement: range || hasTime ? 'legend' : 'label', hasFrame: true, filled: value !== null }, (field) => {
                const hasSeveralInputs = range || hasTime;
                const labelInput = (label: string) => (hasSeveralInputs ? field.member(h.input).attr('aria-label', label) : field.control(h.input));
                const inputLabels = range
                    ? ([
                          { day: labels.start, time: labels.startTime },
                          { day: labels.end, time: labels.endTime },
                      ] as const)
                    : ([{ day: frame.label, time: labels.time }] as const);
                const iconButton = { variant: 'ghost', size: 'xs', shape: 'square' } as const;
                const inputs = inputLabels.flatMap((label, inputIndex) => [
                    inputIndex === 0 ? undefined : h.span.key(`separator-${inputIndex}`).attr('aria-hidden', 'true').children('–'),
                    input(labelInput(label.day).key(`day-${inputIndex}`), inputIndex),
                    hasTime
                        ? InputTime.Editable(h, {
                              key: `time-${inputIndex}`,
                              props: { value: Option.getOrNull(Option.map(Option.fromUndefinedOr(instants[inputIndex]), toTimeOfDay)), step: precision === 'second' ? Duration.seconds(1) : undefined, disabled: field.disabled || instants[inputIndex] === undefined, readOnly: frame.busy },
                              onEmit: ({ time }) =>
                                  time === null
                                      ? undefined
                                      : notify(
                                            options,
                                            instants.map((instant, index) => (index === inputIndex ? replaceParts(instant, { ...timeOfDayParts(time), millisecond: 0 }) : DateTime.toUtc(instant))),
                                        ),
                              view: (timeInput) => timeInput.input(labelInput(label.time)).attrs({ placeholder: timeInput.pattern, 'data-time': '' }),
                          })
                        : undefined,
                ]);
                return (hasSeveralInputs ? field.group(h.div) : h.div).attrs({ class: 'part-dateInputs' }).children(
                    inputs,
                    popover.trigger({ element: decorate(h.button, 'button', iconButton).attrs({ id: triggerId, 'aria-label': labels.open }), disabled: field.disabled }).children(Icon(h, CalendarDays)),
                    popover.portal(h.div)?.children(
                        popover.positioner(h.div).children(
                            decorate(popover.popup(h.div), 'popup')
                                .attr('aria-label', frame.label)
                                .children(
                                    calendar.root(h.div).children(
                                        calendar.months.map((month, index) =>
                                            h.section.key(`${index}`).children(
                                                h.header.children(
                                                    calendar.previous(decorate(h.button, 'button', iconButton).attr('aria-label', labels.previous)).children(Icon(h, ChevronLeft, { directional: true })),
                                                    month.heading(h.h2).children(month.title),
                                                    calendar.next(decorate(h.button, 'button', iconButton).attr('aria-label', labels.next)).children(Icon(h, ChevronRight, { directional: true })),
                                                ),
                                                month.grid(h.table).children(
                                                    h.thead.children(h.tr.children(calendar.weekdays.map(({ short }, column) => calendar.weekday({ element: h.th, index: column }).children(short)))),
                                                    h.tbody.children(
                                                        month.weeks.map((week, row) =>
                                                            h.tr.key(`${row}`).children(
                                                                week.map((date) => {
                                                                    const dayButton = month.day({ element: h.button.attr('title', describeUnavailable(date)), date });
                                                                    const content = renderDay?.(date);
                                                                    return month.cell({ element: h.td, date }).children(selectNight(dayButton, date).children(h.span.children(calendar.dayNumber(date)), content === undefined ? undefined : h.small.children(content)));
                                                                }),
                                                            ),
                                                        ),
                                                    ),
                                                ),
                                            ),
                                        ),
                                    ),
                                    Record.isEmptyReadonlyRecord(presetsByLabel) && onClear === undefined
                                        ? undefined
                                        : h.footer.children(
                                              Record.collect(presetsByLabel, (label, preset) =>
                                                  selectDays(
                                                      decorate(h.button.key(label), 'button', { variant: 'ghost', size: 's' }),
                                                      listInstants(preset(today)).map((instant) => DateTime.removeTime(toZoned(instant, timeZone))),
                                                  ).children(label),
                                              ),
                                              onClear === undefined ? undefined : selectDays(decorate(h.button.key('clear'), 'button', { variant: 'ghost', size: 's' }), []).children(labels.clear),
                                          ),
                                ),
                        ),
                    ),
                );
            }),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputDate };
