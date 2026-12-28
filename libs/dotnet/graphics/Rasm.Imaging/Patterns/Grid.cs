using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Text.Json;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Two draws of a noise that pull a pattern across and up, in short sides of the picture")]
public sealed record NoiseWarp(NoiseSource Noise, ShortSideLength Distance) {
    internal (Field Across, Field Up) Drawn(PixelExtent extent, HashSeed seed) {
        return (Pull(1u), Pull(2u));

        Field Pull(uint use) => (Noise.Share(seed.Use(use, seed.Draw), FieldPlacement.Default, extent) - 0.5f) * (2f * Distance);
    }
}

[SmartEnum<string>]
public sealed partial class GridPattern {
    public static readonly GridPattern Lines = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Lines)));
    public static readonly GridPattern Checker = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Checker)));
    public static readonly GridPattern Brick = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Brick)));
    public static readonly GridPattern Dots = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Dots)));
    public static readonly GridPattern Hexagon = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Hexagon)));
    public static readonly GridPattern Triangle = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Triangle)));
}

public sealed record Grid(
    GridPattern Pattern,
    FieldPlacement Placement,
    [property: Description("Height of a row of cells")][property: Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)][property: Usual(0.02d, 0.5d)] ShortSideLength Cell,
    [property: Description("Brick width over cell height")] Factor Aspect,
    [property: Description("Shift of alternate rows as a share of a brick")] float Offset,
    Unicolour LineColor,
    Unicolour CellColor,
    [property: Description("Color of alternate checks, which each brick blends toward by a seeded draw")] Unicolour AlternateColor,
    int Seed = 0) : IEffect<Grid> {
    private const float Rise = 0.8660254f;

    public static Grid Default { get; } = new(
        GridPattern.Lines, FieldPlacement.Default, ShortSideLength.Create(1f / 8f), Factor.Unit, 0f, new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d, 0.48d),
        new Unicolour(ColourSpace.Rgb, 0.10d, 0.14d, 0.18d, 0.17d), new Unicolour(ColourSpace.Rgb, 0.88d, 0.83d, 0.72d, 0.23d)) {
        LineWidth = ShortSideLength.Create(PixelExtent.Reference.Share(1.5d)),
    };

    public Option<ShortSideLength> LineWidth { get; init; }

    [Description("Where lines have their full width. They narrow to nothing where coverage falls to zero")]
    public Option<Coverage> Widest { get; init; }

    public Option<NoiseWarp> Warp { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default;

    [Description("Offset every N rows, 0 keeps all rows aligned")]
    [Range(0, 16)]
    public int OffsetPeriod { get; init; } = 2;

    [Description("Width multiplier for shortened rows")]
    public Factor Squash { get; init; } = Factor.Unit;

    [Description("Shorten every N rows, 0 keeps all rows the same width")]
    [Range(0, 16)]
    public int SquashPeriod { get; init; }

    [Description("Share of alternate color available to a randomly colored cell")]
    public Fraction ColorSpread { get; init; } = Fraction.MaxValue;

    [Description("Width over which lines and cell edges soften, one pixel when none")]
    public Option<ShortSideLength> Feather { get; init; }

    public EffectNeeds Needs => Widest.Map(static held => held.Needs).IfNone(EffectNeeds.None) + (Warp.Exists(static held => held.Noise.Animated) ? Clock.Needs : EffectNeeds.None);

    public Option<EffectReach> Reach(EffectContext context)
        => Widest.Match(Some: held => held.Reach(context), None: static () => new EffectReach(0));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from widths in context.Varied(input, new Varying<float>(LineWidth.Share) { Follows = Widest })
           let drawn = Drawn(context.Canvas, context.Seeded(Seed), context.Placed(widths).Followed)
           select Some<EffectResult>(new EffectResult.Layer(context.Painted(drawn, Clock.At(context).Held.TotalSeconds, Feather.Pixels(context.Canvas))));

    [Description("The grid over a whole picture. A line grows no wider than what covers a whole cell")]
    public Field Drawn(PixelExtent extent, HashSeed seed, Option<Field> widths = default) {
        (bool dotted, bool alternating) = (Pattern == GridPattern.Dots, Pattern == GridPattern.Checker);
        Vector4 cell = Field.Light(CellColor);
        float whole = Pattern.Map(
            lines: 1f, checker: 1f, brick: 1f, dots: float.Hypot(1f, (float)Aspect * (SquashPeriod > 0 ? float.Max((float)Squash, 1f) : 1f)), hexagon: 2f * Rise, triangle: 1f / (2f * Rise));
        float scale = (dotted ? 2f : 1f) / Cell;
        field_placement place = Placement.Laid(extent);
        Option<(Field Across, Field Up)> pull = Warp.Map(warp => warp.Drawn(extent, seed));
        Field strap = Read(shading_ornament_reading.strap);
        return dotted || Pattern == GridPattern.Lines ? strap * LineColor : Field.Lerp(alternating
            ? Field.Lerp(cell, AlternateColor, Read(shading_ornament_reading.piece).Y)
            : Field.Lerp(cell, Vector4.Lerp(cell, Field.Light(AlternateColor), (float)ColorSpread), Read(shading_ornament_reading.piece).Z), LineColor, strap);

        RecordField<field_ornament> Read(shading_ornament_reading reading) {
            RecordField<field_ornament> ornament = Field.Of(new field_ornament {
                design = new shading_ornament_design {
                    form = dotted ? shading_ornament_form.drawn : shading_ornament_form.sides,
                    courses = new shading_ornament_courses {
                        length = (float)Aspect, offset = Offset, offset_every = uint.CreateSaturating(OffsetPeriod),
                        squash = (float)Squash, squash_every = uint.CreateSaturating(SquashPeriod), alternating = alternating ? 1u : 0u,
                    },
                },
                strap = new shading_ornament_strap { width = float.Min(scale * LineWidth.Share, whole), crown = 1f, seed = seed.Hashed },
                place = place, size = Cell, reading = reading,
            });
            ornament = pull.Fold(ornament, (held, move) => held
                .Following(static (ref field_ornament grid) => ref grid.place.origin.X, move.Across + place.origin.X)
                .Following(static (ref field_ornament grid) => ref grid.place.origin.Y, place.origin.Y - move.Up));
            ornament = widths.Fold(ornament, (held, width) => held.Following(static (ref field_ornament grid) => ref grid.strap.width, Field.Min(width * scale, whole)));
            return Pattern == GridPattern.Hexagon ? Celled(new Vector2(1.5f, Rise), new Vector2(0f, 2f * Rise), Even(6, Vector2.Zero, 0d))
                : Pattern == GridPattern.Triangle ? Celled(
                    Vector2.UnitX, new Vector2(0.5f, Rise), Even(3, new Vector2(0.5f, Rise / 3f), 7d / 6d), Even(3, new Vector2(1f, Rise * 2f / 3f), 1d / 6d))
                : ornament;

            RecordField<field_ornament> Celled(Vector2 along, Vector2 up, params Seq<Seq<shading_ornament_corner>> cells)
                => ornament.With(held => held with { design = new shading_ornament_design { along = along, up = up, form = held.design.form } })
                    .Listing(static (ref field_ornament held) => ref held.design.corners, [.. cells.Flatten()])
                    .Listing(static (ref field_ornament held) => ref held.design.tiles, [.. cells.Map(static (cell, kind) => new shading_ornament_tile { corners = (uint)cell.Count, kind = (uint)kind })]);
        }

        static Seq<shading_ornament_corner> Even(int sides, Vector2 middle, double first)
            => toSeq(Range(0, sides)).Map(corner => {
                (double sine, double cosine) = double.SinCosPi(first + 2d * corner / sides);
                return new shading_ornament_corner { place = middle + new Vector2((float)cosine, (float)sine) * (float)(0.5d / double.SinPi(1d / sides)) };
            }).Strict();
    }
}

public sealed record Stripes(
    WaveProfile Profile,
    FieldPlacement Placement,
    [property: Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)][property: Usual(0.02d, 0.5d)] ShortSideLength Wavelength,
    [property: Description("Angle folding the stripes into chevrons about the vertical axis of their placement")] Angle Bend,
    [property: Description("Start of the first wave in turns")] float Phase,
    [property: Description("Waves passing per second")] float Speed,
    ColorRamp Colors) : IEffect<Stripes> {
    public static Stripes Default { get; } = new(WaveProfile.Sine, FieldPlacement.Default, ShortSideLength.Create(float.Tau / 20f), Angle.Zero, 0f, 0f,
        Ramps.Threshold(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d, 0.4d), Fraction.MinValue, Fraction.MaxValue));

    [Description("Share of a square-wave period occupied by the last ramp color")]
    public Fraction Duty { get; init; } = Fraction.Half;

    [Description("Where the last color lasts for its full share of a square wave")]
    public Option<Coverage> Longest { get; init; }

    public Option<NoiseWarp> Warp { get; init; }

    [Description("Blend from straight or bent stripes to concentric rings")]
    public Fraction Radial { get; init; }

    public static Stripes Rings { get; } = Default with { Radial = Fraction.MaxValue };

    public EffectClock Clock { get; init; } = EffectClock.Default;

    private Option<Coverage> Square => Longest.Filter(_ => Profile == WaveProfile.Square);

    public EffectNeeds Needs => Square.Map(static held => held.Needs).IfNone(EffectNeeds.None) + (Speed is not 0f || Warp.Exists(static held => held.Noise.Animated) ? Clock.Needs : EffectNeeds.None);

    public Option<EffectReach> Reach(EffectContext context)
        => Square.Match(Some: held => held.Reach(context), None: static () => new EffectReach(0));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from duties in context.Varied(input, new Varying<float>((float)Duty) { Follows = Square })
           let seconds = Clock.At(context).Held.TotalSeconds
           from colors in Drawn(context.Canvas, seconds, context.Placed(duties).Followed, context.Seeded(0))
           select Some<EffectResult>(new EffectResult.Layer(context.Painted(colors, seconds)));

    [Description("The stripes over a whole picture, so many seconds after they began to pass")]
    public Fin<Field> Drawn(PixelExtent extent, double seconds = 0d, Option<Field> duties = default, HashSeed seed = default)
        => from colors in Field.Ramped(Colors)
           let travel = Speed * seconds
           let start = Phase % 1f + travel % 1d + double.FusedMultiplyAdd(Speed, seconds, -travel) % 1d
           let pull = Warp.Map(warp => warp.Drawn(extent, seed))
           let up = pull.Fold(Placement.Way(extent, Vector2.Zero, Vector2.UnitY), static (way, move) => way - move.Up)
           let across = pull.Fold(Placement.Way(extent, Vector2.Zero, Vector2.UnitX), static (way, move) => way - move.Across)
           let bend = double.SinCos(Bend.Radians)
           let straight = Bend == Angle.Zero ? up : Field.Abs(across) * (float)bend.Sin + up * (float)bend.Cos
           let rings = pull.IsSome ? Field.Hypot(across, up) : Placement.Radius(extent, Vector2.Zero, Vector2.UnitX)
           let way = (float)Radial switch {
               0f => straight,
               1f => rings,
               var share => Field.Lerp(straight, rings, share),
           }
           let phase = (way + (float)(start - double.Floor(start)) * Wavelength).Repeated(Wavelength).Y
           select duties.Filter(_ => Profile == WaveProfile.Square).Match(
               Some: duty => Field.Lerp(colors.Knots[0].Value, colors.Knots[^1].Value, Field.Above(phase, 1f - duty)),
               None: () => phase.Through(Waved(colors)));

    [Description("Colors along one wave, whose level runs over them. A square one gives the last of them for the share stated as its duty")]
    private Response<Vector4> Waved(Response<Vector4> colors) {
        const int Samples = 128;
        Seq<Knot<Vector4>> knots = colors.Knots;
        return colors with {
            Knots = Profile switch {
                WaveProfile.Sawtooth => knots,
                WaveProfile.Square => [knots[0] with { At = 0d }, knots[0] with { At = 1d - (float)Duty }, knots[^1] with { At = 1d - (float)Duty }, knots[^1] with { At = 1d }],
                WaveProfile.Triangle => There(knots.Map(static knot => knot with { At = knot.At / 2d })),
                WaveProfile.Sine => There(knots.Zip(knots.Tail).Bind(static span => Rising(span.First, span.Second)) + knots.Last.ToSeq().Map(static knot => knot with { At = Turn(knot.At) })),
            },
        };

        static Seq<Knot<Vector4>> There(Seq<Knot<Vector4>> rising) => (rising + rising.Rev().Map(static knot => knot with { At = 1d - knot.At })).Strict();

        static double Turn(double level) => double.AcosPi(1d - 2d * double.Clamp(level, 0d, 1d)) / 2d;

        static Seq<Knot<Vector4>> Rising(Knot<Vector4> low, Knot<Vector4> high) {
            (double start, double end) = (Turn(low.At), Turn(high.At));
            int steps = int.Max((int)double.Ceiling((end - start) * Samples), 1);
            return toSeq(Range(0, steps)).Map(step => {
                double turn = double.Lerp(start, end, (double)step / steps);
                double level = (1d - double.CosPi(2d * turn)) / 2d;
                return step is 0 ? low with { At = start } : new Knot<Vector4>(turn, Vector4.Lerp(low.Value, high.Value, (float)((level - low.At) / (high.At - low.At))));
            });
        }
    }
}
