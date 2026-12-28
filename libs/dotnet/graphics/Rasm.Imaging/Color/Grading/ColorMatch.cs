using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet.Units;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ColorMatch(
    Option<string> Reference,
    [property: Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] float Strength = 0.65f,
    [property: Description("Share of light and contrast matched from the reference")][property: Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] float Tone = 1f,
    [property: Description("Share of color cast and palette matched from the reference")][property: Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] float Color = 1f,
    [property: Description("How strongly whites, grays, and blacks resist taking on a tint")][property: Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] float NeutralProtection = 0.75f,
    [property: Description("How strongly the protected color resists shifting toward the reference")][property: Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] float Protection = 0.75f)
    : IEffect<ColorMatch>, IDomains<ColorMatch> {
    public static ColorMatch Default { get; } = new(None);

    public static Seq<DomainRule<ColorMatch>> Domains { get; } = [
        DomainRule.Of(static (ColorMatch state) => state.Reference, static _ => EffectFiles.Picture),
        DomainRule.Of(static (ColorMatch state) => state.Measured, static _ => EffectFiles.Picture),
    ];

    [Description("More pictures of the same look. The match follows all of them")]
    public Seq<string> References { get; init; }
    [Description("Picture the difference is measured on, which then changes every view of a set or every frame of a shot alike. None measures each picture on its own")]
    public Option<string> Measured { get; init; }
    [Description("Greatest change of any color as an Oklab distance")]
    [Range(0.01f, 2f)] public float Limit { get; init; } = 0.25f;
    [Description("Color to leave alone, such as skin")]
    public Unicolour ProtectedColor { get; init; } = new(ColourSpace.Oklab, 0.7d, 0.05d, 0.06d);
    [Description("Oklab distance over which the protected color is left alone")]
    [Range(0.01f, 1f)] public float ProtectedReach { get; init; } = 0.1f;
    [Description("Parts of the picture to leave alone")]
    public Option<Coverage> Kept { get; init; }
    [Description("Colors of the picture that have to arrive at a color of the reference")]
    public Seq<ColorAnchor> Anchors { get; init; }
    [Description("Parts of the picture that follow references of their own, as a face and the sky. The pictures above lead what these leave")]
    public Seq<MatchedPart> Parts { get; init; }

    private Seq<MatchedPart> Matched
        => Parts.Add(new MatchedPart(Coverage.Whole, Reference) { References = References, Strength = Strength, Tone = Tone, Color = Color, Anchors = Anchors })
            .Filter(static part => !part.Pictures.IsEmpty).Strict();

    public EffectNeeds Needs
        => Matched switch {
            var parts when parts.ForAll(static part => part.Inactive) => EffectNeeds.None,
            var parts => parts.Fold(new EffectNeeds { Images = Measured.ToSeq() } + Kept.Map(static coverage => coverage.Needs).IfNone(EffectNeeds.None),
                static (needs, part) => needs + new EffectNeeds { Images = part.Pictures } + part.Where.Needs),
        };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        ColorEncoding linear = ColorEncoding.LinearSrgb;
        Picture source = input.Converted(context.Encoding, linear);
        Seq<MatchedPart> parts = Matched;
        return parts.ForAll(static part => part.Inactive) ? Option<EffectResult>.None
            : from measured in Measured.Traverse(context.Image).As()
              from kept in Kept.Traverse(coverage => coverage.Plane(input, context)).As()
              from regions in parts.Traverse(part => Region(part, measured)).As()
              select Some<EffectResult>(context.Field(new Matching.Apply(source, regions, kept.Flatten())).Converted(linear, context.Encoding));

        Fin<Matching.Region> Region(MatchedPart part, Option<PixelFrame> measured)
            => from frames in part.Pictures.Traverse(context.Image).As()
               from matte in part.Where.Plane(input, context)
               from counted in measured.Match(Some: frame => part.Where.Plane(Picture.Of(frame, context.Encoding), context), None: () => Fin.Succ(matte))
               select new Matching.Region(new Picture.Generated(Matching.Lattice.Extent, new Matching.Lattice(
                   measured.Map(frame => Picture.Of(frame, linear)).IfNone(source), frames.Map(frame => Picture.Of(frame, linear))) { Matte = counted })) {
                   Matte = matte, Strength = part.Strength, Tone = part.Tone, Color = part.Color, Limit = Limit, NeutralProtection = NeutralProtection, Protection = Protection,
                   ProtectedColor = ColorAnchor.Lab(ProtectedColor), ProtectedReach = ProtectedReach, Anchors = part.Anchors.Map(static anchor => anchor.Move).Strict(),
               };
    }
}

[Description("A part of a picture that follows references of its own. The alpha of a reference says how much of each of its pixels counts")]
public sealed record MatchedPart(Coverage Where, Option<string> Reference = default) : IDomains<MatchedPart> {
    public static Seq<DomainRule<MatchedPart>> Domains { get; } = [DomainRule.Of(static (MatchedPart state) => state.Reference, static _ => EffectFiles.Picture)];

    [Description("More pictures of the same look. The match follows all of them")]
    public Seq<string> References { get; init; }
    [Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] public float Strength { get; init; } = 0.65f;
    [Description("Share of light and contrast matched from the reference")]
    [Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] public float Tone { get; init; } = 1f;
    [Description("Share of color cast and palette matched from the reference")]
    [Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] public float Color { get; init; } = 1f;
    [Description("Colors of the part that have to arrive at a color of the reference")]
    public Seq<ColorAnchor> Anchors { get; init; }

    internal Seq<string> Pictures => Reference.ToSeq() + References;

    internal bool Inactive => Anchors.IsEmpty && (Strength is 0f || (Tone is 0f && Color is 0f));
}

[Description("A color of the picture and the one it has to become, such as a gray card seen in both pictures. No protection holds it back")]
public sealed record ColorAnchor(Unicolour From, Unicolour To) {
    [Description("How far around it the rest follows, in lightness, in chroma and across hue. All of the part when unset")]
    public Option<Vector3> Reach { get; init; }

    internal (Vector3 From, Vector3 To, Vector3 Reach) Move => (Lab(From), Lab(To), Reach.IfNone(new Vector3(float.PositiveInfinity)));

    internal static Vector3 Lab(Unicolour color) => new((float)color.Oklab.L, (float)color.Oklab.A, (float)color.Oklab.B);
}

public closed record Matching : ProceduralField {
    public sealed record Lattice(Picture Source, Seq<Picture> References) : Matching {
        private const int Side = 25;

        public static PixelExtent Extent { get; } = PixelExtent.Validated(Side * Side, Side).ThrowIfFail();

        [Description("Share of each pixel of the source that counts, in red")] public Option<Picture> Matte { get; init; }
        public int Rounds { get; init; } = 12;
        public int Smoothing { get; init; } = 2;
        public uint Seed { get; init; }
        public float Adaptation { get; init; } = 0.75f;
        public float Span { get; init; } = 1.25f;
        public float Clipping { get; init; } = 0.98f;

        [Description("Light the table reaches. A brighter color changes as the brightest there does")]
        public float Peak { get; init; } = 1f;
    }

    [Description("Gives every region the changes of its own table, in one pass over the picture")]
    public sealed record Apply(Picture Source, Seq<Region> Regions, Option<Picture> Kept) : Matching;

    [Description("How far a part of a picture follows its table. One without a matte takes what the others leave")]
    public sealed record Region(Picture.Generated Transfer) {
        [Description("Share of each pixel the region takes, in red")] public Option<Picture> Matte { get; init; }
        public float Strength { get; init; } = 1f;
        public float Tone { get; init; } = 1f;
        public float Color { get; init; } = 1f;
        public float Limit { get; init; } = 0.25f;
        public float NeutralProtection { get; init; }
        public float NeutralReach { get; init; } = 0.03f;
        public Vector3 ProtectedColor { get; init; }
        public float ProtectedReach { get; init; } = 0.1f;
        public float Protection { get; init; }
        [Description("Oklab colors that have to arrive, each with its reach in lightness, in chroma and across hue")] public Seq<(Vector3 From, Vector3 To, Vector3 Reach)> Anchors { get; init; }
    }
}
