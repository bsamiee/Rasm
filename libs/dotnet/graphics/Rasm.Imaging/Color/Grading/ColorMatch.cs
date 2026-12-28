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

    private Seq<string> Pictures => Reference.ToSeq() + References;

    public EffectNeeds Needs => Inactive ? EffectNeeds.None : new EffectNeeds { Images = Pictures + Measured.ToSeq() } + Kept.Map(static coverage => coverage.Needs).IfNone(EffectNeeds.None);

    private bool Inactive => Strength is 0f || (Tone is 0f && Color is 0f);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Inactive || Pictures.IsEmpty ? Option<EffectResult>.None
            : from frames in Pictures.Traverse(context.Image).As()
              from measured in Measured.Traverse(context.Image).As()
              from kept in Kept.Traverse(coverage => coverage.Plane(input, context)).As()
              let linear = ColorEncoding.LinearSrgb
              let source = input.Converted(context.Encoding, linear)
              let lattice = new Picture.Generated(Matching.Lattice.Extent, new Matching.Lattice(
                  measured.Map(frame => Picture.Of(frame, linear)).IfNone(source), frames.Map(frame => Picture.Of(frame, linear))))
              let matched = context.Field(new Matching.Apply(source, lattice, kept.Flatten()) {
                  Strength = Strength, Tone = Tone, Color = Color, Limit = Limit, NeutralProtection = NeutralProtection, Protection = Protection,
                  ProtectedColor = new Vector3((float)ProtectedColor.Oklab.L, (float)ProtectedColor.Oklab.A, (float)ProtectedColor.Oklab.B), ProtectedReach = ProtectedReach,
              })
              select Some<EffectResult>(matched.Converted(linear, context.Encoding));
}

public closed record Matching : ProceduralField {
    public sealed record Lattice(Picture Source, Seq<Picture> References) : Matching {
        private const int Side = 25;

        public static PixelExtent Extent { get; } = PixelExtent.Validated(Side * Side, Side).ThrowIfFail();

        public int Rounds { get; init; } = 12;
        public int Smoothing { get; init; } = 2;
        public uint Seed { get; init; }
        public float Adaptation { get; init; } = 0.75f;
        public float Span { get; init; } = 1.25f;
        public float Clipping { get; init; } = 0.98f;

        [Description("Light the table reaches. A brighter color changes as the brightest there does")]
        public float Peak { get; init; } = 1f;
    }

    public sealed record Apply(Picture Source, Picture.Generated Transfer, Option<Picture> Kept) : Matching {
        public float Strength { get; init; } = 1f;
        public float Tone { get; init; } = 1f;
        public float Color { get; init; } = 1f;
        public float Limit { get; init; } = 0.25f;
        public float NeutralProtection { get; init; }
        public float NeutralReach { get; init; } = 0.03f;
        public Vector3 ProtectedColor { get; init; }
        public float ProtectedReach { get; init; } = 0.1f;
        public float Protection { get; init; }
    }
}
