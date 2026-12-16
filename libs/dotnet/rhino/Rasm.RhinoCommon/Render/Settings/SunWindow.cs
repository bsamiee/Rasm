using NodaTime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Settings;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class SunWindow {

    // --- [STATE]

    public LocalDateTime Start { get; }

    public LocalDateTime End { get; }

    public Period Step { get; }

    public AnimationProperties.CaptureTypes CaptureType
        => Step.HasTimeComponent switch {
            true => AnimationProperties.CaptureTypes.DaySunStudy,
            false => AnimationProperties.CaptureTypes.SeasonalSunStudy,
        };

    public Seq<LocalDateTime> Frames
        => toSeq(Enumerable.Range(0, int.CreateChecked(Period.Between(Start, End, PeriodUnits.Ticks).Ticks / Stride) + 1).Select(index => Start.PlusTicks(index * Stride)));

    private long Stride => Step.ToDuration().BclCompatibleTicks;

    // --- [WINDOWS]

    public static Fin<SunWindow> Day(LocalDate date, LocalTime from, LocalTime until, Period step) => Validated(date.At(from), date.At(until), step);

    public static Fin<SunWindow> Season(LocalDate from, LocalDate until, LocalTime at, Period step) => Validated(from.At(at), until.At(at), step);

    [MethodShape]
    public static Fin<SunWindow> Validated(LocalDateTime start, LocalDateTime end, Period step)
        => TryCreate(start, end, step, out SunWindow? window, out Fault<RhinoReason>? fault) ? window : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref LocalDateTime start, ref LocalDateTime end, ref Period step)
        => validationError = Fault.Rejection(Rule(start, end, step), RhinoReason.Invalid);

    private static Fin<Unit> Rule(LocalDateTime start, LocalDateTime end, Period step)
        => (Fault.Unless(start <= end, RhinoReason.Invalid, (start, end)),
            Fault.Unless(start.Year >= Sun.MinYear && end.Year <= Sun.MaxYear, RhinoReason.OutOfRange, (start, end, Sun.MinYear, Sun.MaxYear)),
            Fault.Unless(step.Years is 0 && step.Months is 0 && step.HasTimeComponent switch {
                true => !step.HasDateComponent && start.Date == end.Date,
                false => start.TimeOfDay == end.TimeOfDay,
            }, RhinoReason.Invalid, step)
                .Bind(_ => Conversions.Whole(step.ToDuration(), step.HasTimeComponent switch {
                    true => NodaTime.Duration.FromMinutes(1),
                    false => NodaTime.Duration.FromDays(1),
                }))
                .Bind(static count => Fault.Unless(count > 0, RhinoReason.OutOfRange, count)))
            .Apply(static (_, _, _) => unit)
            .As();

    // --- [ANIMATION]

    public static Fin<Option<SunWindow>> Read(AnimationProperties properties)
        => properties.CaptureType switch {
            AnimationProperties.CaptureTypes.DaySunStudy => Studied(properties, Period.FromMinutes(properties.MinutesBetweenFrames)),
            AnimationProperties.CaptureTypes.SeasonalSunStudy => Studied(properties, Period.FromDays(properties.DaysBetweenFrames)),
            _ => Option<SunWindow>.None,
        };

    private static Fin<Option<SunWindow>> Studied(AnimationProperties held, Period step)
        => Validated(
            new LocalDateTime(held.StartYear, held.StartMonth, held.StartDay, held.StartHour, held.StartMinutes, held.StartSeconds),
            new LocalDateTime(held.EndYear, held.EndMonth, held.EndDay, held.EndHour, held.EndMinutes, held.EndSeconds),
            step).Map(Some);

    internal Unit Write(AnimationProperties properties)
        => ignore((
            (properties.StartYear, properties.StartMonth, properties.StartDay, properties.StartHour, properties.StartMinutes, properties.StartSeconds) =
                (Start.Year, Start.Month, Start.Day, Start.Hour, Start.Minute, Start.Second),
            (properties.EndYear, properties.EndMonth, properties.EndDay, properties.EndHour, properties.EndMinutes, properties.EndSeconds) =
                (End.Year, End.Month, End.Day, End.Hour, End.Minute, End.Second),
            properties.CaptureType = CaptureType,
            Step.HasTimeComponent switch {
                true => properties.MinutesBetweenFrames = (int)Step.ToDuration().TotalMinutes,
                false => properties.DaysBetweenFrames = (int)Step.ToDuration().TotalDays,
            }));
}
