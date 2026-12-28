using System.ComponentModel;
using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Geometry.Paths;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;
using UnitsNet;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Vectors;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Drawing another one shows through")]
public sealed record VectorMask(VectorDrawing Drawing) {
    [Description("What of the drawing lets the other show")] public MaskKey Key { get; init; } = new MaskKey.Alpha();
    public bool Inverted { get; init; }

    public static VectorMask Clip(VectorPath outline, VectorFillRule rule = VectorFillRule.NonZero)
        => new(new VectorDrawing.Shape(outline, new VectorInk.Fill(Css.Black) { Rule = rule }));
}

public closed record VectorDrawing {
    [Description("Inks from the lowest to the topmost, which meet what lies below as one object")]
    public sealed record Shape(VectorPath Path, params Seq<VectorInk> Inks) : VectorDrawing;

    [Description("Drawings from the lowest to the topmost")]
    public sealed record Group(params Seq<VectorDrawing> Drawings) : VectorDrawing {
        [Description("Blends its drawings with each other alone before the group meets what lies below")] public bool Isolated { get; init; }
    }

    public static UnitsNet.Length UserUnit { get; } = UnitsNet.Length.FromInches(QuantityValue.FromTerms(1, 96));

    [Description("Length one unit measures, that of the drawing around it where none is stated, 1/96 inch where none is around it")]
    public Option<UnitsNet.Length> Unit { get; init; }
    [Description("Placement in the drawing around it, in the units of that drawing")] public Matrix3x2 Transform { get; init; } = Matrix3x2.Identity;
    [Description("In the units of the drawing it masks")] public Option<VectorMask> Mask { get; init; }
    public Fraction Opacity { get; init; } = Fraction.MaxValue;
    public BlendingMode Blend { get; init; } = BlendingMode.Normal;

    public (Matrix3x2 Placement, UnitsNet.Length Unit) Placed(UnitsNet.Length around) {
        UnitsNet.Length unit = Unit.IfNone(around);
        return (Matrix3x2.CreateScale((float)(unit / around).ToDouble()) * Transform, unit);
    }
}
