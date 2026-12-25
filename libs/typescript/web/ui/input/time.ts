import { Format } from '@rasm/intl/format';
import { Array, DateTime, Duration, Number, Option, Schema } from 'effect';
import { Command, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { formatTimeOfDay, TimeField, TimeOfDay, timeOfDayParts } from 'effect/ui/kit';
import { InputField } from '#/input/field';
import { LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const secondsPerDay = Duration.toSeconds('1 day');

const unitSeconds = { hour: Duration.toSeconds('1 hour'), minute: Duration.toSeconds('1 minute'), second: 1, dayPeriod: secondsPerDay / 2 } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Messages = UiSchema.TaggedEnum({ Stepped: { time: TimeOfDay, start: Schema.Int, end: Schema.Int }, Committed: { time: Schema.NullOr(TimeOfDay) } });

const Events = UiSchema.TaggedEnum({ Stepped: { time: TimeOfDay }, Committed: { time: Schema.NullOr(TimeOfDay) } });

interface TimeLimits {
    readonly minimum?: TimeOfDay | undefined;
    readonly maximum?: TimeOfDay | undefined;
    readonly step?: Duration.Input | undefined;
}

interface TimeUnit {
    readonly type: keyof typeof unitSeconds;
    readonly start: number;
    readonly end: number;
}

interface Options<Msg, R> extends InputField<TimeOfDay, Msg, R>, TimeLimits {
    readonly presentation?: 'field' | 'wheels' | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toSeconds = (time: TimeOfDay): number => {
    const { hour, minute, second } = timeOfDayParts(time);
    return hour * unitSeconds.hour + minute * unitSeconds.minute + second;
};

const fromSeconds = (seconds: number): TimeOfDay => {
    const time = Duration.seconds(((seconds % secondsPerDay) + secondsPerDay) % secondsPerDay).pipe(Duration.toMillis, DateTime.makeUnsafe, DateTime.formatIso);
    return TimeOfDay.make(time.slice(11, seconds % unitSeconds.minute === 0 ? 16 : 19));
};

const isWithinLimits = (time: TimeOfDay, { minimum, maximum }: TimeLimits): boolean => {
    const isAfterMinimum = minimum === undefined || time >= minimum;
    const isBeforeMaximum = maximum === undefined || time <= maximum;
    return minimum !== undefined && maximum !== undefined && minimum > maximum ? isAfterMinimum || isBeforeMaximum : isAfterMinimum && isBeforeMaximum;
};

const resolveClock = (locale: Intl.Locale, seconds: boolean) => {
    const { hourCycle } = Format.of(locale).dateOptions({ hour: 'numeric' });
    return { locale: locale.toString(), seconds, hourCycle: hourCycle === 'h11' || hourCycle === 'h12' ? 'h12' : 'h23' } as const;
};

const locateUnits = (time: TimeOfDay, locale: Intl.Locale, { seconds, hourCycle }: ReturnType<typeof resolveClock>): readonly TimeUnit[] =>
    Array.mapAccum(Format.of(locale).dateParts(DateTime.makeUnsafe(Duration.toMillis(Duration.seconds(toSeconds(time)))), { hour: 'numeric', minute: '2-digit', ...(seconds && { second: '2-digit' }), hourCycle, timeZone: 'UTC' }), 0, (start, { type, value }) => [
        start + value.length,
        { type, start, end: start + value.length },
    ])[1].filter((part): part is TimeUnit => part.type in unitSeconds);

const stepTime = (time: TimeOfDay, unit: keyof typeof unitSeconds, direction: 1 | -1, limit: TimeLimits): Option.Option<TimeOfDay> => {
    const seconds = toSeconds(time);
    const stepSeconds = Duration.toSeconds(limit.step ?? '1 minute');
    const size = { ...unitSeconds, minute: Math.max(stepSeconds, unitSeconds.minute), second: Math.min(stepSeconds, unitSeconds.minute) }[unit];
    const nextMultiple = direction > 0 ? Math.floor(seconds / size) + 1 : Math.ceil(seconds / size) - 1;
    const next = unit === 'minute' || unit === 'second' ? nextMultiple * size : seconds + direction * size;
    return Option.liftPredicate(fromSeconds(next), (nextTime) => isWithinLimits(nextTime, limit));
};

const TimeInput = Html.ref('InputTime', 'input');

const EditableTime = Html.component({
    name: 'InputTime',
    props: Schema.Struct({ value: Schema.NullOr(TimeOfDay), minimum: Schema.optional(TimeOfDay), maximum: Schema.optional(TimeOfDay), step: Schema.optional(Schema.Duration), disabled: Schema.optional(Schema.Boolean), readOnly: Schema.optional(Schema.Boolean) }),
    model: Schema.Null,
    message: Messages,
    events: Events,
    reads: { locale: { provider: LocaleProvider, optional: true } },
    restore: false,
}).make({
    init: () => null,
    update: { Committed: ($, { time }) => $.emit(Events.Committed({ time })), Stepped: ($, { time, start, end }) => $.run(Command.asNoop(HtmlCommand.Select.make({ ref: TimeInput, options: { start, end } }))).emit(Events.Stepped({ time })) },
    parts: (p) => {
        const { value, minimum, maximum, step, disabled, readOnly } = p.props;
        const locale = p.reads.locale ?? LocaleProvider.text(p.reads.locale).locale;
        const clock = resolveClock(locale, step !== undefined && Duration.toSeconds(step) < unitSeconds.minute);
        const isLocked = disabled === true || readOnly === true;
        return p.child(TimeField, {
            props: { value, disabled, readOnly, ...clock },
            onEmit: { Committed: ({ time }) => Messages.Committed({ time }) },
            parts: (time) => ({
                pattern: time.pattern,
                input: p.part(time.input, (b) =>
                    b.ref(TimeInput).on(
                        'keydown',
                        ({ key, alt, ctrl, meta, shift, selectionStart }) => {
                            const direction = Object.entries({ ArrowUp: 1, ArrowDown: -1 } as const).find(([name]) => name === key)?.[1];
                            const isUnchangeable = isLocked || alt || ctrl || meta || shift || value === null || time.inputValue !== formatTimeOfDay(value, clock);
                            const caretPosition = selectionStart ?? 0;
                            const unit = isUnchangeable ? undefined : locateUnits(value, locale, clock).find(({ start, end }) => Number.between(caretPosition, { minimum: start, maximum: end }));
                            const next = isUnchangeable || direction === undefined || unit === undefined ? Option.none() : stepTime(value, unit.type, direction, { minimum, maximum, step });
                            return Option.getOrUndefined(
                                Option.map(next, (nextTime) => {
                                    const { start, end } = locateUnits(nextTime, locale, clock).find(({ type }) => type === unit?.type) ?? { start: caretPosition, end: caretPosition };
                                    return Messages.Stepped({ time: nextTime, start, end });
                                }),
                            );
                        },
                        { preventDefault: true },
                    ),
                ),
            }),
        });
    },
});

const draw = <Msg, R = never>(h: Html.H<Msg>, { minimum, maximum, step, presentation = 'field', value, onUpdate, onCommit, onClear, ...frame }: Options<Msg, R>) => {
    const commit = (time: TimeOfDay | null) => (time === null ? onClear : (onCommit ?? onUpdate)?.(time));
    const stepSeconds = step === undefined ? undefined : Duration.fromInputUnsafe(step);
    return InputField(h, { ...frame, named: 'label', framed: true, filled: value !== null }, (field) =>
        presentation === 'wheels'
            ? field
                  .control(h.input.attrs({ type: 'time', min: minimum, max: maximum, step: stepSeconds === undefined ? undefined : `${Duration.toSeconds(stepSeconds)}` }))
                  .value(value ?? '')
                  .on('change', ({ value: text }) => commit(Option.getOrNull(Schema.decodeOption(TimeOfDay)(text))))
            : EditableTime(h, {
                  props: { value, minimum, maximum, step: stepSeconds, disabled: field.disabled, readOnly: frame.busy },
                  onEmit: { Stepped: ({ time }) => (onUpdate ?? onCommit)?.(time), Committed: ({ time }) => commit(time) },
                  view: (time) => time.input(field.control(h.input)).attr('placeholder', time.pattern),
              }),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const InputTime = Object.assign(draw, { Editable: EditableTime });

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputTime };
