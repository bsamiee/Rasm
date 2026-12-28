using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.IO.Hashing;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Depth;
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
    [Description("Pixels it was saved at, those of the save before when empty")]
    public Option<PixelExtent> Size { get; init; }

    [Description("Pixels cut from its left and top before it was saved, which move the grid of its blocks. The picture keeps its size")]
    public Point Cut { get; init; }
}

[Description("Picture of a coded stream, which is made from every one before it. A renderer goes on from the nearest it kept")]
public sealed record CodedFrame(
    CodecStream Settings,
    [property: Description("What the encoder is given, in display code values")] Picture Picture,
    [property: Description("Pictures of the stream before this one")] int Number,
    [property: Description("Names the picture with all it comes from, so equal keys show equal pictures")] UInt128 Key,
    [property: Description("An earlier picture of the stream, by its number")] Func<int, Fin<CodedFrame>> Earlier) : ProceduralField {
    public NodaTime.Duration Time { get; init; }

    [Description("Time since the picture before")]
    public NodaTime.Duration Interval { get; init; }

    [Description("Motion of the picture, which the encoder codes it by")]
    public Option<(Picture Vectors, motion_field Field)> Motion { get; init; }

    [Description("Motion that carries what was shown in place of the picture's own, with the seconds of its clip that pass in a second")]
    public Option<(Picture Vectors, motion_field Field, float Pace)> Drag { get; init; }

    [Description("Pictures that stale blocks fall back to")]
    public Seq<Picture> Older { get; init; }

    public HashSeed Seed { get; init; }
}

public sealed partial record CodecStream : IEffect<CodecStream> {
    [Description("A still saved as a JPEG file once, with every line it has")]
    internal static CodecStream SavedAgain => new() { Saves = 1, Coded = None, Correction = new() { Quality = 75, Color = JpegColor.Ratio420 } };

    [Description("Clip whose motion carries what was shown, in place of the picture's own")]
    public Option<Clip> Clip { get; init; }

    [Description("Time of the shot at which the stream begins, with its first picture whole. Before it the shot stays as it is")]
    public NodaTime.Duration Opening { get; init; }

    [Description("Line count the picture is coded at, its width kept to aspect and a stream's to whole blocks, so a small copy and the print itself code the same picture. Omit to code every line")]
    public Option<ScanLines> Coded { get; init; } = ScanLines.Create(480);

    [Description("How many pictures back the ones lie that stale blocks fall back to")]
    public Seq<int> Older { get; init; } = [8, 24];

    [Description("Times the picture is saved as a JPEG file in place of a stream, each save of the one before. 0 resizes it alone")]
    [Range(0d, 1000d)]
    public Option<int> Saves { get; init; }

    public bool Idle => Saves == Some(0) && Coded.IsNone;

    public EffectNeeds Needs => Saves.IsSome ? EffectNeeds.None : new() { Time = true, Shot = true, Clips = Clip.Map(static clip => clip.Path).ToSeq() };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        Transfer encoding = context.Codes;
        double column = Saves.IsSome ? 1d : Partition.Smallest;
        return from stated in Coded.Traverse(lines => PixelExtent.Validated(
                   int.CreateSaturating(column * double.Max(1d, double.Round(context.Extent.Width * (double)lines / (context.Extent.Height * column), MidpointRounding.ToEven))), lines)).As()
               let size = stated.IfNone(context.Extent)
               from shown in Saves.Match(
                   Some: saves => Sent(light => Saved(new Picture.Point(light, encoding.Encode), saves, context.Extent, size).Straight),
                   None: () => context.Number - context.Numbered(Opening) is >= 0 and var number
                       ? Frame(number, size, context).Bind(frame => Sent(_ => Sized(new Picture.Generated(size, frame), size, context.Extent)))
                       : Option<Picture>.None)
               select shown.Map(static picture => (EffectResult)picture);

        Fin<Option<Picture>> Sent(Func<Picture, Picture> signal)
            => context.Transmitted(input, light => Fin.Succ(light.Recolored(new Picture.Point(signal(light), encoding.Decode)))).Map(Some);
    }

    private Picture Saved(Picture signal, int saves, PixelExtent extent, PixelExtent size)
        => saves > 0
            ? new Picture.Quantized(signal, new QuantizationScheme.Jpeg(toSeq(Enumerable.Repeat(new JpegSave(Correction) { Size = size }, saves))))
            : Sized(Sized(signal, extent, size), size, extent);

    private static Picture Sized(Picture picture, PixelExtent held, PixelExtent wanted) => held == wanted ? picture : new Picture.Filtered(picture, new ImageFilter.Scale(wanted, Sampling.Linear));

    // --- [STREAM]

    private Fin<CodedFrame> Frame(int number, PixelExtent size, EffectContext context) {
        int first = context.Numbered(Opening);
        double rate = context.Shot.Map(static shot => shot.Rate).IfNone(Files.Clip.PicturesPerSecond);
        return Clip.Traverse(context.Clip).As().Bind(clip => {
            Seq<UInt128> keys = toSeq(Range(0, number + 1)).Scan(UInt128.Zero, (held, at) => new XxHash128().Integer(held).Integer(context.Key(first + at))
                .Optional(clip.Bind(sequence => Clip.Bind(settings => settings.At(context with { Time = Some(Moment(at)) }, sequence).Map(shown => sequence.Key(shown.Index)))), static (digest, key) => digest.Integer(key))
                .GetCurrentHashAsUInt128()).Tail.Strict();
            return Built(number);

            Fin<CodedFrame> Built(int at)
                => from now in Signal(at)
                   from before in at is 0 ? Option<Picture>.None : Signal(at - 1).Map(static held => Some(held.Picture))
                   from drag in now.State.Clip.Traverse(held => now.Context.Clip(held).Map(sequence => held.Motion(now.Context, sequence))).As()
                   from older in now.State is { Damage.Stale: > 0f, Older: var back } ? back.Traverse(count => Signal(int.Max(at - int.Max(count, 1), 0)).Map(static held => held.Picture)).As() : Fin.Succ<Seq<Picture>>([])
                   select new CodedFrame(now.State, now.Picture, at, keys[at], Built) {
                       Time = Moment(at),
                       Interval = NodaTime.Duration.FromSeconds(1d / rate),
                       Motion = before.Map(earlier => (
                           (Picture)new Picture.Generated(size, new Reprojection.Flow(now.Picture, earlier, FlowSettings.Default)), ShadingTypes.motion_field_displacement((float)(-1d / rate)))),
                       Drag = drag.Flatten(),
                       Older = older.Strict(),
                       Seed = now.Context.Seeded(now.State.Damage.Seed, (uint)at),
                   };
        });

        NodaTime.Duration Moment(int at) => NodaTime.Duration.FromSeconds((first + at) / rate);

        Fin<(CodecStream State, Picture Picture, EffectContext Context)> Signal(int at)
            => context.Ahead(first + at, Some(size)).Map(held => (
                (CodecStream)held.State,
                Sized(new Picture.Point((held.Context.DisplayReferred ? held.Input : held.Context.Decoded(held.Input)).Straight, held.Context.Codes.Encode), held.Context.Extent, size),
                held.Context));
    }
}
