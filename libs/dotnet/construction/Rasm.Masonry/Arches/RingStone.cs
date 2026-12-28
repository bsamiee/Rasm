using System.ComponentModel;
using System.Numerics;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Statics;

namespace Rasm.Masonry.Arches;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Stone of a ring between two beds, its inner edge from the left and its outer edge back from the right")]
public sealed record RingStone(UnitKind Kind, UnitAddress Address, Seq<ArcVertex> Inner, Seq<ArcVertex> Outer) {
    public Joint Start => new(Inner[0].Position, Outer[^1].Position);

    public Joint End => new(Inner[^1].Position, Outer[0].Position);

    public (double Inner, double Outer) Lengths => (ArcPolygon.Length(Inner), ArcPolygon.Length(Outer));

    private Complex Along {
        get {
            Complex sum = Start.Span / Complex.Abs(Start.Span) + End.Span / Complex.Abs(End.Span);
            return sum / Complex.Abs(sum);
        }
    }

    public MasonryUnit Unit => MasonryUnit.Of(Kind, Address, new ArcPolygon((Inner + Outer).Strict()), Along);

    [Description("The whole brick that fits between the beds")]
    internal RingStone Whole() {
        (Complex left, Complex right, Complex along) = (Start.Intrados, End.Intrados, Along);
        Complex reach = along * double.Min(along.Dot(Start.Span), along.Dot(End.Span));
        return this with { Inner = [new(left), new(right)], Outer = [new(right + reach), new(left + reach)] };
    }
}
