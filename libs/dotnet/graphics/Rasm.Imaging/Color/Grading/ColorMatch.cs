using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using UnitsNet.Units;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ColorMatch(
    Option<string> Reference,
    [property: Unit(RatioUnit.DecimalFraction)][property: Range(0f, 1f)] float Strength = 0.65f,
    [property: Unit(RatioUnit.DecimalFraction)][property: Range(0f, 1f)] float Tone = 1f,
    [property: Unit(RatioUnit.DecimalFraction)][property: Range(0f, 1f)] float Color = 1f,
    [property: Unit(RatioUnit.DecimalFraction)][property: Range(0f, 1f)] float NeutralProtection = 0.75f,
    [property: Unit(RatioUnit.DecimalFraction)][property: Range(0f, 1f)] float Protection = 0.75f)
    : IEffect<ColorMatch>, IDomains<ColorMatch> {
    public static ColorMatch Default { get; } = new(None);

    public static Seq<DomainRule<ColorMatch>> Domains { get; } = [
        DomainRule.Of(static (ColorMatch state) => state.Reference, static _ => EffectFiles.Picture),
        DomainRule.Of(static (ColorMatch state) => state.Measured, static _ => EffectFiles.Picture),
    ];

    public Seq<string> References { get; init; }
    public Option<string> Measured { get; init; }

    [Range(0.01f, 2f)] public float Limit { get; init; } = 0.25f;

    [Range(0.001f, 1f)][Usual(0.01d, 0.1d)] public float NeutralReach { get; init; } = 0.03f;

    public Unicolour ProtectedColor { get; init; } = new(ColourSpace.Oklab, 0.7d, 0.05d, 0.06d);

    [Range(0.01f, 1f)] public float ProtectedReach { get; init; } = 0.1f;

    public MatchFit Fit { get; init; } = MatchFit.Default;
    public Option<Coverage> Kept { get; init; }
    public Seq<ColorAnchor> Anchors { get; init; }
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
              from kept in Kept.Traverse(coverage => coverage.Share(input, context)).As()
              from regions in parts.Traverse(part => Region(part, measured)).As()
              select Some<EffectResult>(context.Generated(new Matching.Apply(source, this, regions, kept)).Converted(linear, context.Encoding));

        Fin<(MatchedPart Part, Picture.Generated Changes, Option<Picture> Matte)> Region(MatchedPart part, Option<PixelFrame> measured)
            => from frames in part.Pictures.Traverse(context.Image).As()
               from matte in part.Where.Plane(input, context)
               from counted in measured.Match(Some: frame => part.Where.Plane(Picture.Of(frame, context.Encoding), context), None: () => matte)
               from table in Matching.Lattice.Extent(Fit)
               select (part, new Picture.Generated(table, new Matching.Lattice(
                   measured.Map(frame => Picture.Of(frame, linear)).IfNone(source), frames.Map(frame => Picture.Of(frame, linear)), Fit) { Matte = counted }), matte);
    }
}

public sealed record MatchedPart(Coverage Where, Option<string> Reference = default) : IDomains<MatchedPart> {
    public static Seq<DomainRule<MatchedPart>> Domains { get; } = [DomainRule.Of(static (MatchedPart state) => state.Reference, static _ => EffectFiles.Picture)];

    public Seq<string> References { get; init; }

    [Unit(RatioUnit.DecimalFraction)][Range(0f, 1f)] public float Strength { get; init; } = 0.65f;

    [Unit(RatioUnit.DecimalFraction)][Range(0f, 1f)] public float Tone { get; init; } = 1f;

    [Unit(RatioUnit.DecimalFraction)][Range(0f, 1f)] public float Color { get; init; } = 1f;

    public Seq<ColorAnchor> Anchors { get; init; }

    internal Seq<string> Pictures => Reference.ToSeq() + References;
    internal bool Inactive => Anchors.IsEmpty && (Strength is 0f || (Tone is 0f && Color is 0f));
}

public sealed record ColorAnchor(Unicolour From, Unicolour To) {
    public Option<Vector3> Reach { get; init; }

    public (Vector3 From, Vector3 To, Vector3 Reach) Move()
        => (Gamut.Vector(From.Oklab), Gamut.Vector(To.Oklab), Reach.IfNone(new Vector3(float.PositiveInfinity)));
}

public closed record Matching : PictureGenerator {
    public sealed record Lattice(Picture Source, Seq<Picture> References, MatchFit Fit) : Matching {
        public Option<Picture> Matte { get; init; }

        public static Fin<PixelExtent> Extent(MatchFit fit) => PixelExtent.Validated(fit.Side * fit.Side, fit.Side);
    }

    public sealed record Apply(Picture Source, ColorMatch Match, Seq<(MatchedPart Part, Picture.Generated Changes, Option<Picture> Matte)> Parts, Option<Picture> Kept) : Matching;
}
