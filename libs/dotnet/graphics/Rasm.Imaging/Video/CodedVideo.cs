using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.IO.Hashing;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;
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

    internal static Fin<StreamFrame> Streamed<T>(T state, Picture input, EffectContext context, double rate, Func<T, Picture, EffectContext, Fin<StreamFrame>> draw) where T : class, IEffect<T> {
        return Keys(context, [], context.Number + 1, Moment).Bind(keys => {
            return Frame(context.Number, state, input, context);

            Fin<StreamFrame> Frame(int number, T settings, Picture picture, EffectContext known)
                => draw(settings, picture, known).Map(frame => frame.Runs ? frame with {
                    Number = number,
                    Key = keys[number],
                    Time = Moment(number),
                    Interval = Some(Moment(1)),
                    Earlier = earlier => context.Ahead(earlier, None).Bind(held => Frame(earlier, (T)held.State, held.Input, held.Context)),
                } : frame);
        });

        NodaTime.Duration Moment(int number) => NodaTime.Duration.FromSeconds(number / rate);
    }

    internal static Fin<Seq<UInt128>> Keys(EffectContext context, Seq<Clip> clips, int count, Func<int, NodaTime.Duration> times)
        => clips.Traverse(clip => context.Clip(clip).Map(held => (Clip: clip, Held: held))).As().Map(played => toSeq(Range(0, count)).Map(times)
            .Scan(UInt128.Zero, (before, time) => new XxHash128().Integer(before).Integer(context.Key(context.Numbered(time)))
                .Rows(played, (digest, row) => digest.Optional(row.Clip.At(context with { Time = Some(time) }, row.Held), (named, shown) => named.Integer(row.Held.Key(shown.Index))))
                .GetCurrentHashAsUInt128()).Tail.Strict());
}

public sealed record CodedFrame(CodedVideo Settings, Picture Picture) : StreamFrame(Picture) {
    public Option<(Picture Vectors, shading_motion_field Field)> Motion { get; init; }

    public Option<(Picture Vectors, shading_motion_field Field, float Pace)> Drag { get; init; }

    public Seq<Picture> Older { get; init; }

    public HashSeed Seed { get; init; }
}

public sealed partial record CodedVideo : IEffect<CodedVideo> {
    internal static CodedVideo SavedAgain => new() { Saves = 1, Coded = None, Correction = new() { Quality = 75, Color = JpegColor.Ycbcr420 } };

    public Option<Clip> Clip { get; init; }

    public NodaTime.Duration Opening { get; init; }

    public Option<ScanLines> Coded { get; init; } = ScanLines.Create(480);

    public Seq<int> Older { get; init; } = [8, 24];

    [Range(0d, 1000d)]
    public Option<int> Saves { get; init; }

    public bool Idle => Saves == Some(0) && Coded.IsNone;

    public EffectNeeds Needs => Saves.IsSome ? EffectNeeds.None : new() { Time = true, Shot = true, Clips = Clip.Map(static clip => clip.Source).ToSeq() };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        Transfer encoding = context.Codes;
        double column = Saves.IsSome ? 1d : Partition.Smallest;
        return from stated in Coded.Traverse(lines => PixelExtent.Validated(
                   int.CreateSaturating(column * double.Max(1d, double.Round(context.Extent.Width * (double)lines / (context.Extent.Height * column), MidpointRounding.ToEven))), lines)).As()
               let size = stated.IfNone(context.Extent)
               from shown in Saves.Match(
                   Some: saves => Sent(light => Saved(new Picture.Transformed(light, encoding.Encode), saves, context.Extent, size).Straight),
                   None: () => context.Number - context.Numbered(Opening) is >= 0 and var number
                       ? Frame(number, size, context).Bind(frame => Sent(_ => Sized(new Picture.Generated(size, frame), size, context.Extent)))
                       : Option<Picture>.None)
               select shown.Map(static picture => (EffectResult)picture);

        Fin<Option<Picture>> Sent(Func<Picture, Picture> signal)
            => context.Transmitted(input, light => light.Recolored(new Picture.Transformed(signal(light), encoding.Decode))).Map(Some);
    }

    private Picture Saved(Picture signal, int saves, PixelExtent extent, PixelExtent size)
        => saves > 0
            ? new Picture.Quantized(signal, new QuantizationScheme.Jpeg(toSeq(Enumerable.Repeat(new JpegSave(Correction) { Size = size }, saves))))
            : Sized(Sized(signal, extent, size), size, extent);

    private static Picture Sized(Picture picture, PixelExtent held, PixelExtent wanted) => held == wanted ? picture : new Picture.Filtered(picture, new ImageFilter.Scale(wanted, Resampling.Linear));

    // --- [STREAM]

    private Fin<StreamFrame> Frame(int number, PixelExtent size, EffectContext context) {
        int first = context.Numbered(Opening);
        double rate = context.Shot.Map(static shot => shot.Rate).IfNone(Files.Clip.PicturesPerSecond);
        return StreamFrame.Keys(context, Clip.ToSeq(), number + 1, Moment).Bind(keys => {
            return Built(number);

            Fin<StreamFrame> Built(int at)
                => from now in Signal(at)
                   from before in at is 0 ? Option<Picture>.None : Signal(at - 1).Map(static held => Some(held.Picture))
                   from drag in now.State.Clip.Traverse(held => now.Context.Clip(held).Map(sequence => held.Motion(now.Context, sequence))).As()
                   from older in now.State is { Damage.Stale: > 0f, Older: var back } ? back.Traverse(count => Signal(int.Max(at - int.Max(count, 1), 0)).Map(static held => held.Picture)).As() : Fin.Succ<Seq<Picture>>([])
                   select (StreamFrame)new CodedFrame(now.State, now.Picture) {
                       Number = at, Key = keys[at], Earlier = Built,
                       Time = Moment(at),
                       Interval = Some(NodaTime.Duration.FromSeconds(1d / rate)),
                       Motion = before.Map(earlier => (
                           (Picture)new Picture.Generated(size, new OpticalFlow(now.Picture, earlier, FlowSettings.Default)), ShadingTypes.shading_motion_field_displacement((float)(-1d / rate)))),
                       Drag = drag.Flatten(),
                       Older = older.Strict(),
                       Seed = now.Context.Seeded(now.State.Damage.Seed, (uint)at),
                   };
        });

        NodaTime.Duration Moment(int at) => NodaTime.Duration.FromSeconds((first + at) / rate);

        Fin<(CodedVideo State, Picture Picture, EffectContext Context)> Signal(int at)
            => context.Ahead(first + at, Some(size)).Map(held => (
                (CodedVideo)held.State,
                Sized(new Picture.Transformed((held.Context.DisplayReferred ? held.Input : held.Context.Decoded(held.Input)).Straight, held.Context.Codes.Encode), held.Context.Extent, size),
                held.Context));
    }
}
