namespace Rasm.Imaging.Effects.Parameters;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<NodaTime.Duration>(SkipIParsable = true, AdditionOperators = OperatorsGeneration.None, SubtractionOperators = OperatorsGeneration.None, MultiplyOperators = OperatorsGeneration.None, DivisionOperators = OperatorsGeneration.None)]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class Hold {
    private static readonly NodaTime.Duration s_shortest = NodaTime.Duration.FromMilliseconds(1);
    private static readonly NodaTime.Duration s_longest = NodaTime.Duration.FromSeconds(8);

    public static Hold MinValue { get; } = new(s_shortest);

    public uint Period(NodaTime.Duration clock) => uint.CreateTruncating(Periods(clock));

    public NodaTime.Duration Held(NodaTime.Duration clock) => NodaTime.Duration.FromNanoseconds(_value.ToInt128Nanoseconds() * Periods(clock));

    private Int128 Periods(NodaTime.Duration clock) {
        (Int128 period, Int128 remainder) = Int128.DivRem(clock.ToInt128Nanoseconds(), _value.ToInt128Nanoseconds());
        return remainder < 0 ? period - 1 : period;
    }

    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref NodaTime.Duration value)
        => validationError = value >= s_shortest && value <= s_longest ? null : Fault.Of(ImagingReason.Range, value);
}
