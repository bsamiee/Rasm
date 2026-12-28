using UnitsNet;

namespace Rasm.Drafting.Annotation;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record TerminatorShape {
    public sealed record Circle(double Radius, bool Filled = true) : TerminatorShape;

    public sealed record Path(Seq<(double Along, double Across)> Vertices, bool Filled) : TerminatorShape;

    public double InwardReach => this switch {
        Circle circle => circle.Radius,
        Path path => double.Max(0d, path.Vertices.Map(static point => point.Along).Max(0d)),
    };
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class Terminator {

    // --- [ISO_129]

    public static readonly Terminator ClosedArrow = new(1, Arrow(Angle.FromDegrees(30), closed: true, filled: true), Iso("5.3"));
    public static readonly Terminator HollowArrow = new(1, Arrow(Angle.FromDegrees(30), closed: true, filled: false), Iso("5.3"));
    public static readonly Terminator OpenArrow = new(1, Arrow(Angle.FromDegrees(30), closed: false, filled: false), Iso("5.3"));
    public static readonly Terminator RightAngleArrow = new(QuantityValue.FromTerms(1, 2), Arrow(Angle.FromDegrees(90), closed: false, filled: false), Iso("5.3"));
    public static readonly Terminator Oblique = new(1, new TerminatorShape.Path([(-0.5d, -0.5d), (0.5d, 0.5d)], Filled: false), Iso("5.3"));
    public static readonly Terminator Dot = new(QuantityValue.FromTerms(1, 2), new TerminatorShape.Circle(0.5d), Iso("5.3"));
    public static readonly Terminator Origin = new(1, new TerminatorShape.Circle(0.5d, Filled: false), Iso("5.3.3"));

    // --- [ASME_Y14]

    public static readonly Terminator SlenderArrow = new(1, new TerminatorShape.Path([(1d, -1d / 6d), (0d, 0d), (1d, 1d / 6d)], Filled: true), Publication.AsmeY14Part2.At("3"));

    public QuantityValue Proportion { get; }
    public TerminatorShape Shape { get; }
    public Clause Source { get; }
    public bool HasLineExtension => this == Oblique;

    public UnitsNet.Length Length(UnitsNet.Length letteringHeight) => letteringHeight * Proportion;

    private static Clause Iso(string number) => Publication.Iso129.At(number);

    private static TerminatorShape.Path Arrow(Angle included, bool closed, bool filled) {
        double half = double.Tan(included.Radians.ToDouble() / 2d);
        Seq<(double Along, double Across)> barbs = [(1d, -half), (0d, 0d), (1d, half)];
        return new(closed && !filled ? barbs.Add(barbs[0]) : barbs, filled);
    }
}
