using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum ModelLineKinds {
    None = 0,
    [Description("Where a plane of the section meets the model")] Cut = 1 << 0,
    [Description("Where a surface turns away from the eye")] Contour = 1 << 1,
    [Description("Free edge of an open surface, or a line that has no surface")] Boundary = 1 << 2,
    [Description("Edge between two parts")] Object = 1 << 3,
    [Description("Edge between two materials")] Material = 1 << 4,
    [Description("Edge where the surface folds")] Crease = 1 << 5,
    [Description("Edge an author marked")] Mark = 1 << 6,
    [Description("Line of one height, or of one value")] Level = 1 << 7,
    [Description("Where light gives way to shade")] Shade = 1 << 8,
}

[Description("What the lines of some kinds are drawn with. A line of several kinds goes to the pen that holds the first of them, in the order the kinds are stated")]
public sealed record ModelPen(ModelLineKinds Kinds) {
    [Description("Stroke of the parts in view. A width and a pattern of Rasm.Drafting fit it as they are, and NonScaling keeps them on a sheet of any scale")]
    public Option<VectorStroke> Visible { get; init; }

    [Description("Stroke of the parts behind a surface")]
    public Option<VectorStroke> Hidden { get; init; }

    [Description("Stroke of the parts of a cut between two solids that show one material")]
    public Option<VectorStroke> Within { get; init; }
}

public closed record ModelLevel {
    [Description("Where the model meets a plane, as a storey, or planes at even heights over it, as the contours of a site")]
    public sealed record Height(ScenePlane Plane) : ModelLevel {
        [Description("Rise from one line to the next. Without one the plane alone draws a line")]
        [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public Option<UnitsNet.Length> Interval { get; init; }

        [Description("Number of the material it is drawn on, as a site beside a building. Without one every material has it")]
        public Option<uint> Material { get; init; }
    }

    [Description("Where the numbers its vertices carry are one value: the multiples of an interval within the range, or its low end alone without one")]
    public sealed record Value(LevelRange Range) : ModelLevel {
        [Range(0f, float.MaxValue, MinimumIsExclusive = true)] public Option<float> Interval { get; init; }
    }

    [Description("Where the light of a lamp gives way to shade")]
    public sealed record Shade(LampPlace Lamp) : ModelLevel;
}

[Description("How the lines of a model are found and drawn. The first pen lies on top")]
public sealed record ModelLines(params Seq<ModelPen> Pens) {
    [Description("Cuts wide, outlines and edges thinner, and what lies behind them dashed")]
    public static ModelLines Default { get; } = new(
        new ModelPen(ModelLineKinds.Cut) { Visible = Some(Stroke(0.7m)), Within = Some(Stroke(0.18m)) },
        new ModelPen(ModelLineKinds.Contour | ModelLineKinds.Boundary | ModelLineKinds.Object) {
            Visible = Some(Stroke(0.35m)), Hidden = Some(Stroke(0.18m) with { Dashes = [UnitsNet.Length.FromMillimeters(2.16m), UnitsNet.Length.FromMillimeters(0.54m)] }),
        },
        new ModelPen(ModelLineKinds.Material | ModelLineKinds.Crease | ModelLineKinds.Mark) { Visible = Some(Stroke(0.18m)) });

    [Description("Lines of equal height, value or light. Those of the section and the contour of smooth surfaces come with the pens that draw them")]
    public Seq<ModelLevel> Levels { get; init; }

    [Description("Turn between two faces above which their edge is a crease")]
    [Range(0d, double.Pi), Usual(0.1745329d, 1.0471976d)] public Angle Crease { get; init; } = Angle.FromDegrees(30d);

    [Description("Share of its distance a line may lie behind a surface and still count as in view")]
    [Range(0f, 1f), Usual(0d, 0.01d)] public float Bias { get; init; } = 0.002f;

    [Description("Pixels of the camera between two places along a line that are looked at. A sheet takes a camera of as many pixels as its lines should end by")]
    [Range(0.125f, float.MaxValue), Usual(0.5d, 4d)] public float Spacing { get; init; } = 1f;

    [Description("Places on either side whose majority decides whether one is in view, so a line does not break up along an edge")]
    [Range(0, 16)] public int Steadied { get; init; } = 2;

    private static VectorStroke Stroke(decimal millimeters) => new(Css.Black, UnitsNet.Length.FromMillimeters(millimeters)) { NonScaling = true };
}
