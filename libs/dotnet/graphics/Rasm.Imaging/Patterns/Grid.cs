using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using System.Text.Json;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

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
    [property: Description("Height of a row of cells")][property: Usual(0.02d, 0.5d)] ShortSideLength Cell,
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

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        double edge = Feather.Pixels(context.Canvas);
        double deviation = double.Sqrt(double.Max(edge * edge - 1d, 0d) / 12d);
        return from sized in Fault.Unless(Cell > 0f && (float)Aspect > 0f, ImagingReason.Range, (Cell, Aspect))
               from drawn in deviation is 0d ? context.Painted(Drawn(Placement.Laid(context.Canvas), Cell, context.Seeded(Seed))) : Softened(deviation, context)
               select Some<EffectResult>(new EffectResult.Layer(drawn));
    }

    [Description("The grid at a place, its cells so high in the lengths of that place. A line grows no wider than what covers a whole cell")]
    public Field Drawn(field_placement place, float cell, HashSeed seed) {
        bool dotted = Pattern == GridPattern.Dots;
        bool alternating = Pattern == GridPattern.Checker;
        float whole = Pattern.Map(
            lines: 1f, checker: 1f, brick: 1f, dots: float.Hypot(1f, (float)Aspect * (SquashPeriod > 0 ? float.Max((float)Squash, 1f) : 1f)), hexagon: 2f * Rise, triangle: 1f / (2f * Rise));
        RecordField<field_ornament> strap = Read(shading_ornament_reading.strap);
        return dotted || Pattern == GridPattern.Lines
            ? strap.Combined(field_operation.product, LineColor, field_lane.x)
            : ((Field)CellColor)
                .Combined(field_operation.over, AlternateColor, share: alternating ? 1f : (float)ColorSpread, within: Read(shading_ornament_reading.piece), withinLane: alternating ? field_lane.y : field_lane.z)
                .Combined(field_operation.over, LineColor, within: strap);

        RecordField<field_ornament> Read(shading_ornament_reading reading) {
            RecordField<field_ornament> ornament = Field.Of(new field_ornament {
                design = new shading_ornament_design {
                    form = dotted ? shading_ornament_form.drawn : shading_ornament_form.sides,
                    courses = new shading_ornament_courses {
                        length = (float)Aspect, offset = Offset, offset_every = uint.CreateSaturating(OffsetPeriod),
                        squash = (float)Squash, squash_every = uint.CreateSaturating(SquashPeriod), alternating = alternating ? 1u : 0u,
                    },
                },
                strap = new shading_ornament_strap { width = float.Min((dotted ? 2f : 1f) * LineWidth.Share / Cell, whole), crown = 1f, seed = seed.Hashed },
                place = place, size = cell, reading = reading,
            });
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

    [Description("The same grid through an edge wider than a pixel, drawn past its sides so that the blur meets nothing but the grid there")]
    private Fin<Picture> Softened(double deviation, EffectContext context) {
        int margin = int.Min((int)double.Ceiling(4d * deviation), ((int)ShadingTypes.grid_longest_side - int.Max(context.Extent.Width, context.Extent.Height)) / 2);
        return PixelExtent.Validated(context.Extent.Width + 2 * margin, context.Extent.Height + 2 * margin).Map(Picture (around) => {
            Vector2 middle = Vector2.Transform(Vector2.Zero, context.Shares(Placement)) * context.Extent.Point(Vector2.One) + new Vector2(margin) - around.Point(Vector2.One) / 2f;
            Field grid = Drawn(Placement.Laid(context.Canvas) with { origin = new Vector3(middle / around.ShortSide, 0f) }, Cell * context.Canvas.ShortSide / around.ShortSide, context.Seeded(Seed));
            return new Picture.Filtered(
                new Picture.Filtered(grid.Drawn(around), new ImageFilter.Gaussian(deviation, WrapMode.Clamp)),
                new ImageFilter.Crop(new Rectangle(margin, margin, context.Extent.Width, context.Extent.Height))).Converted(ColorEncoding.LinearSrgb, context.Encoding);
        });
    }
}

public sealed record Stripes(
    WaveProfile Profile,
    FieldPlacement Placement,
    [property: Usual(0.02d, 0.5d)] ShortSideLength Wavelength,
    [property: Description("Angle folding the stripes into chevrons about the vertical axis of their placement")] Angle Bend,
    [property: Description("Start of the first wave in turns")] float Phase,
    [property: Description("Waves passing per second")] float Speed,
    ColorRamp Colors) : IEffect<Stripes> {
    public static Stripes Default { get; } = new(WaveProfile.Sine, FieldPlacement.Default, ShortSideLength.Create(float.Tau / 20f), Angle.Zero, 0f, 0f,
        Ramps.Threshold(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d, 0.4d), Fraction.MinValue, Fraction.MaxValue));

    [Description("Share of a square-wave period occupied by the last ramp color")]
    public Fraction Duty { get; init; } = Fraction.Half;

    [Description("Blend from straight or bent stripes to concentric rings")]
    public Fraction Radial { get; init; }

    public static Stripes Rings { get; } = Default with { Radial = Fraction.MaxValue };

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs
        => Speed switch {
            0f => EffectNeeds.None,
            _ => Clock.Needs,
        };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from span in Fault.Unless(Wavelength > 0f, ImagingReason.Range, Wavelength)
           from colors in FieldAnswer.Of(Colors)
           let time = Clock.At(context).Held.TotalSeconds
           let travel = Speed * time
           let start = Phase % 1f + travel % 1d + double.FusedMultiplyAdd(Speed, time, -travel) % 1d
           let up = Placement.Way(context.Canvas, Vector2.Zero, Vector2.UnitY)
           let bend = double.SinCos(Bend.Radians)
           let straight = Bend == Angle.Zero ? up
               : Placement.Way(context.Canvas, Vector2.Zero, Vector2.UnitX).Combined(field_operation.apart, 0f) * (float)bend.Sin + up * (float)bend.Cos
           let rings = Placement.Way(context.Canvas, Vector2.Zero, Vector2.UnitX, field_ramp_shape.radial)
           let way = (float)Radial switch {
               0f => straight,
               1f => rings,
               var share => straight.Combined(field_operation.over, rings, share: share),
           }
           select Some<EffectResult>(new EffectResult.Layer(context.Painted(
               (way + (float)(start - double.Floor(start)) * Wavelength).Repeated(Wavelength).Through(colors.Along(Profile, (float)Duty), field_lane.y))));
}
