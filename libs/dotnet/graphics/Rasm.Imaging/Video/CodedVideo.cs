using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.IO.Hashing;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Storage.Digests;

namespace Rasm.Imaging.Video;

// --- [TYPES] ---------------------------------------------------------------------------

[ValueObject<int>(
    ConversionToKeyMemberType = ConversionOperatorsGeneration.None, UnsafeConversionToKeyMemberType = ConversionOperatorsGeneration.Implicit, SkipIParsable = true,
    AdditionOperators = OperatorsGeneration.None, SubtractionOperators = OperatorsGeneration.None,
    MultiplyOperators = OperatorsGeneration.None, DivisionOperators = OperatorsGeneration.None)]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class ScanLines {
    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref int value) => validationError = value >= 1 ? null : Fault.Of(ImagingReason.Range, value);
}

public sealed record JpegSave(Jpeg Coding) {
    public Option<PixelExtent> Size { get; init; }
    public Point Cut { get; init; }
}

public closed record StreamFrame(Picture Picture) : PictureGenerator {
    public int Number { get; init; }
    public UInt128 Key { get; init; }
    public Func<int, Fin<StreamFrame>> Earlier { get; init; } = static number => Fault.Of(ImagingReason.Missing, (nameof(StreamFrame), number));
    public NodaTime.Duration Time { get; init; }
    public Option<NodaTime.Duration> Interval { get; init; }
    public bool Runs { get; init; } = true;
    public Option<PixelExtent> Passing { get; init; }

    internal static Fin<StreamFrame> Streamed<T>(T state, Picture input, EffectContext context, double rate, Func<T, Picture, EffectContext, Fin<StreamFrame>> draw) where T : class, IEffect<T>
        => Keyed<StreamFrame>(context, [], context.Number, rate, (at, earlier) =>
            (at.Current ? draw(state, input, context) : context.Ahead(at.Number, None).Bind(held => draw((T)held.State, held.Input, held.Context)))
                .Map(frame => frame.Runs ? frame with {
                    Number = at.Number,
                    Key = at.Key,
                    Time = at.Time,
                    Interval = Some(NodaTime.Duration.FromSeconds(1d / rate)),
                    Earlier = earlier,
                } : frame));

    internal static Fin<T> Keyed<T>(EffectContext context, Seq<Clip> clips, int last, double rate,
        Func<(int Number, NodaTime.Duration Time, UInt128 Key, bool Current), Func<int, Fin<T>>, Fin<T>> draw, int first = 0) {
        return clips.Traverse(clip => context.Clip(clip).Map(held => (Clip: clip, Held: held))).As().Bind(played => {
            Seq<UInt128> keys = toSeq(Range(0, last + 1)).Map(Moment).Scan(UInt128.Zero, (before, time) => new XxHash128().Integer(before).Integer(context.Key(context.Numbered(time)))
                .Rows(played, (digest, row) => digest.Optional(row.Clip.At(context with { Time = Some(time) }, row.Held), (named, shown) => named.Integer(row.Held.Key(shown.Index))))
                .GetCurrentHashAsUInt128()).Tail.Strict();
            return Frame(last, current: true);

            Fin<T> Frame(int number, bool current)
                => number >= 0 && number < keys.Count ? draw((number, Moment(number), keys[number], current), earlier => Frame(earlier, current: false))
                    : Fault.Of(ImagingReason.Missing, (nameof(StreamFrame), number));
        });

        NodaTime.Duration Moment(int number) => NodaTime.Duration.FromSeconds((first + number) / rate);
    }
}

public sealed record CodedFrame(CodedVideo Settings, Picture Picture) : StreamFrame(Picture) {
    public Option<(Picture Vectors, shading_motion_field Field)> Motion { get; init; }
    public Option<(Picture Vectors, shading_motion_field Field, float Pace)> Drag { get; init; }
    public Seq<Picture> Older { get; init; }
    public HashSeed Seed { get; init; }
}

public sealed partial record CodedVideo : IEffect<CodedVideo> {
    public Option<Clip> Clip { get; init; }
    public NodaTime.Duration Opening { get; init; }
    public Option<ScanLines> Coded { get; init; } = ScanLines.Create(480);
    public Seq<int> Older { get; init; } = [8, 24];

    [Range(0d, 1000d)]
    public Option<int> Saves { get; init; }

    internal static CodedVideo SavedAgain => new() { Saves = 1, Coded = None, Correction = new() { Quality = 75, Color = JpegColor.Ycbcr420 } };

    public bool Idle => Saves == Some(0) && Coded.IsNone;
    public EffectNeeds Needs => Saves.IsSome ? EffectNeeds.None : new() { Time = true, Shot = true, Clips = Clip.Map(static clip => clip.Source).ToSeq() };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        ColorEncoding encoding = context.Codes;
        double column = Saves.IsSome ? 1d : Partition.Smallest;
        return from stated in Coded.Traverse(lines => PixelExtent.Validated(
                   int.CreateSaturating(column * double.Max(1d, double.Round(context.Extent.Width * (double)lines / (context.Extent.Height * column), MidpointRounding.ToEven))), lines)).As()
               let size = stated.IfNone(context.Extent)
               from shown in Saves.Match(
                   Some: saves => Sent(light => Saved(new Picture.Transformed(light, encoding.Encode) { Encoding = encoding }, saves, context.Extent, size).Straight),
                   None: () => context.Number - context.Numbered(Opening) is >= 0 and var number
                       ? Frame(number, size, context).Bind(frame => Sent(_ => new Picture.Generated(size, frame).Scaled(size, context.Extent)))
                       : Option<Picture>.None)
               select shown.Map(static picture => (EffectResult)picture);

        Fin<Option<Picture>> Sent(Func<Picture, Picture> signal)
            => context.Transmitted(input, light => light.Recolored(new Picture.Transformed(signal(light), encoding.Decode))).Map(Some);
    }

    private Picture Saved(Picture signal, int saves, PixelExtent extent, PixelExtent size)
        => saves > 0
            ? new Picture.Quantized(signal, new QuantizationScheme.Jpeg(toSeq(Enumerable.Repeat(new JpegSave(Correction) { Size = size }, saves))))
            : signal.Scaled(extent, size).Scaled(size, extent);

    private Fin<StreamFrame> Frame(int number, PixelExtent size, EffectContext context) {
        int first = context.Numbered(Opening);
        double rate = context.Rate;
        return StreamFrame.Keyed<StreamFrame>(context, Clip.ToSeq(), number, rate, (at, earlier) =>
            from now in Signal(at.Number)
            from before in at.Number is 0 ? Option<Picture>.None : Signal(at.Number - 1).Map(static held => Some(held.Picture))
            from drag in now.State.Clip.Traverse(held => now.Context.Clip(held).Map(sequence => held.Motion(now.Context, sequence))).As()
            from older in now.State is { Damage.Stale: > 0f, Older: var back } ? back.Traverse(count => Signal(int.Max(at.Number - int.Max(count, 1), 0)).Map(static held => held.Picture)).As() : Fin.Succ<Seq<Picture>>([])
            select (StreamFrame)new CodedFrame(now.State, now.Picture) {
                Number = at.Number, Key = at.Key, Earlier = earlier, Time = at.Time, Interval = Some(NodaTime.Duration.FromSeconds(1d / rate)),
                Motion = before.Map(previous => (
                    (Picture)new Picture.Generated(size, new OpticalFlow(now.Picture, previous, FlowSettings.Default)), ShadingTypes.shading_motion_field_displacement((float)(-1d / rate)))),
                Drag = drag.Flatten(),
                Older = older.Strict(),
                Seed = now.Context.Seeded(now.State.Damage.Seed, (uint)at.Number),
            }, first);

        Fin<(CodedVideo State, Picture Picture, EffectContext Context)> Signal(int at)
            => context.Ahead(first + at, Some(size)).Map(held => (
                (CodedVideo)held.State,
                new Picture.Transformed((held.Context.DisplayReferred ? held.Input : held.Context.Decoded(held.Input)).Straight, held.Context.Codes.Encode) { Encoding = held.Context.Codes }
                    .Scaled(held.Context.Extent, size),
                held.Context));
    }
}
