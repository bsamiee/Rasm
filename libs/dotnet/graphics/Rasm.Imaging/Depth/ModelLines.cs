using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum ModelLineKinds {
    None = 0,
    Cut = 1 << 0,
    Contour = 1 << 1,
    Boundary = 1 << 2,
    Object = 1 << 3,
    Material = 1 << 4,
    Crease = 1 << 5,
    Mark = 1 << 6,
    Level = 1 << 7,
    Shade = 1 << 8,
}

public sealed record ModelPen(ModelLineKinds Kinds) {
    public Option<VectorStroke> Visible { get; init; }
    public Option<VectorStroke> Hidden { get; init; }
    public Option<VectorStroke> Within { get; init; }
    public Option<VectorStroke> Beneath { get; init; }
}

public closed record ModelLevel {
    public sealed record Height(ScenePlane Plane) : ModelLevel {
        public Option<UnitsNet.Length> Interval { get; init; }
        public Option<uint> Material { get; init; }
    }

    public sealed record Value(LevelRange Range) : ModelLevel {
        public Option<float> Interval { get; init; }
    }

    public sealed record Shade(LampPlace Lamp) : ModelLevel;
}

public sealed record ModelLines(params Seq<ModelPen> Pens) {
    public static ModelLines Default { get; } = new(
        new ModelPen(ModelLineKinds.Cut) { Visible = Some(Stroke(0.7m)), Within = Some(Stroke(0.18m)) },
        new ModelPen(ModelLineKinds.Contour | ModelLineKinds.Boundary | ModelLineKinds.Object) {
            Visible = Some(Stroke(0.35m)), Hidden = Some(Stroke(0.18m) with { Dashes = [UnitsNet.Length.FromMillimeters(2.16m), UnitsNet.Length.FromMillimeters(0.54m)] }),
        },
        new ModelPen(ModelLineKinds.Material | ModelLineKinds.Crease | ModelLineKinds.Mark) { Visible = Some(Stroke(0.18m)) });

    public Seq<ModelLevel> Levels { get; init; }
    public Angle Crease { get; init; } = Angle.FromDegrees(30d);
    public float Bias { get; init; } = 0.002f;
    public float Spacing { get; init; } = 1f;
    public int Steadied { get; init; } = 2;
    public uint Stations { get; init; }
    public UnitsNet.Length Reach { get; init; }
    public UnitsNet.Length Pixel { get; init; } = VectorDrawing.UserUnit;

    private static VectorStroke Stroke(decimal millimeters) => new(Css.Black, UnitsNet.Length.FromMillimeters(millimeters)) { Unit = VectorUnit.Pixels };
}
