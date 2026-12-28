using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<uint>]
public sealed partial class MarkProjection {
    public static readonly MarkProjection Model = new(0u);
    public static readonly MarkProjection Plane = new(1u);
    public static readonly MarkProjection Screen = new(2u);
}

[Description("Where marks lie and how large a unit of their pattern is")]
public sealed record MarkPaper(MarkProjection Projection) {
    public Vector3 Origin { get; init; }
    public Vector3 Across { get; init; } = Vector3.UnitX;
    public Vector3 Up { get; init; } = Vector3.UnitY;

    [Description("Length of a unit of the pattern in meters, or in pixels on the screen")]
    public float Unit { get; init; } = 1f;

    [Description("Pixels below which a unit grows by its next step, with zero keeping one size")]
    public float Least { get; init; }

    [Range(2, int.MaxValue)] public int Growth { get; init; } = 2;

    [Description("Most steps a unit grows by, with none growing as far as the view asks")]
    public Option<uint> Steps { get; init; }

    [Range(0f, 1f)] public float Aspect { get; init; } = 0.2f;

    [Description("Sharpness with which one plane gives way to the next, with zero using only the strongest projection")]
    public float Sharpness { get; init; }

    [Description("Units of the pattern over which an edge of a mark fades")]
    public float Softness { get; init; }

    public static MarkPaper Spaced(float pixels) => new(MarkProjection.Model) { Unit = 1e-6f, Least = pixels };
}

[Description("Parallel lines, dashes, dots or strokes, with lengths in units of their pattern and widths as shares of their spacing")]
public sealed record HatchLines(UnitsNet.Angle Angle, [property: Range(0f, 1.414214f)] float Width) {
    public Vector2 Origin { get; init; }

    [Description("Numbers of the line and of the repeat at the origin, so a pattern started again nearer keeps its strays")]
    public (int Line, int Repeat) First { get; init; }

    public float Spacing { get; init; } = 1f;

    [Description("Way along the line by which each next one begins later")]
    public float Shift { get; init; }

    [Description("Width in pixels at every distance, with zero taking the share of the spacing")]
    public float Pen { get; init; }

    [Range(0f, 0.5f)] public float Wander { get; init; }
    public float Wave { get; init; } = 2f;

    [Description("Lengths that repeat along each line, drawn above zero, left open below zero and a round dot at zero")]
    public Seq<float> Dashes { get; init; }

    [Description("Longest loose stroke in spacings, with zero drawing lines without ends")]
    [Range(0f, 256f)] public float Length { get; init; }

    [Range(0f, 1f)] public float Onset { get; init; }
    [Range(0f, 2f)] public float Full { get; init; } = 1f;
    [Range(0f, 1f)] public float Breaking { get; init; }
    [Range(0f, 1f)] public float Jitter { get; init; }
    [Range(0f, 1f)] public float Shortening { get; init; }
    [Range(0f, 1f)] public float Thinning { get; init; }

    [Description("Share of the spacing in which a whole row of strokes lies away from its place")][Range(0f, 1f)] public float Unevenness { get; init; }
    [Description("Farthest a stroke turns away from its row to either side")] public UnitsNet.Angle Leaning { get; init; } = UnitsNet.Angle.Zero;
    [Description("Share of its width a stroke has where it begins and where it ends")] public Vector2 Pressure { get; init; }
    [Description("Share of its length over which a stroke gains its full width, and over which it loses it")] public Vector2 Taper { get; init; }
}

[Description("Lines in one ink, on every surface or on those of one material and one cutting plane")]
public sealed record SurfaceMark(HatchLines Lines, Vector4 Ink) {
    public Option<uint> Material { get; init; }

    [Description("Cutting plane counted from one, with zero for surfaces no plane opened")]
    public Option<uint> Cut { get; init; }
}
