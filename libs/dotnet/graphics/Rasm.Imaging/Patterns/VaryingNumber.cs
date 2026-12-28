using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record VaryingNumber(float Value, float Least = 0f, Option<Picture> Coverage = default) {
    public bool IsVarying => Coverage.IsSome && Value is not 0f && Least is not 1f;

    [Description("Part of a larger picture that coverage lies over, as shares of it. All of it when unset")]
    public Option<UnitRect> Area { get; init; }

    internal bool Whole => Value is 1f && !IsVarying;

    [Description("The same number where the picture it varies with shows a part of a larger one, in which it is read")]
    internal VaryingNumber Within(PixelExtent whole, Rectangle part) {
        return this with { Area = new UnitRect(Shares(part.Location), Shares(part.Location + part.Size)) };

        UnitPoint Shares(Point at) => UnitPoint.Clamped(new Vector2(at.X, at.Y) / whole.Point(Vector2.One));
    }

    [Description("It at each place, between the share it keeps where the picture is 0 and the whole of it where the picture is 1. None where it is the same everywhere")]
    public Option<Field> Followed => Coverage.Filter(_ => IsVarying).Map(picture => Field.Of(Some(picture), area: Area).X.Through((0f, Value * Least), (1f, Value)));

    [Description("Share of that magnitude at each place, from 0 to 1. None where it is the same everywhere")]
    internal Option<Picture> Shares
        => Coverage.Filter(_ => IsVarying).Map(Picture (coverage) => new Picture.Transformed(coverage.Opaque, new ColorTransform.Range(Some((0f, Least * Value / Magnitude)), Some((1f, Value / Magnitude)))));

    [Description("Farthest it goes from 0")]
    public float Magnitude => float.Abs(IsVarying ? float.MaxMagnitude(Value, Value * Least) : Value);
}
