using UnitsNet;

namespace Rasm.Drafting.Annotation;

// --- [MODELS] --------------------------------------------------------------------------

public closed record TerminatorShape {
    public sealed record Blank : TerminatorShape;

    public sealed record Circle(double Radius) : TerminatorShape;

    public sealed record Path(Seq<(double Along, double Across)> Vertices, bool Filled) : TerminatorShape;

    public double InwardReach => this switch {
        Blank => 0d,
        Circle circle => circle.Radius,
        Path path => double.Max(0d, path.Vertices.Map(static point => point.Along).Max(0d)),
    };
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class Terminator {
    private static Seq<(double Along, double Across)> Arrow { get; } = [(1d, -0.25d), (0d, 0d), (1d, 0.25d)];

    public static readonly Terminator ClosedArrow = new(1, new TerminatorShape.Path(Arrow, Filled: true));
    public static readonly Terminator OpenArrow = new(1, new TerminatorShape.Path(Arrow, Filled: false));
    public static readonly Terminator Oblique = new(1, new TerminatorShape.Path([(-0.5d, -0.5d), (0.5d, 0.5d)], Filled: false));
    public static readonly Terminator Dot = new(QuantityValue.FromTerms(1, 2), new TerminatorShape.Circle(0.5d));

    public QuantityValue Proportion { get; }
    public TerminatorShape Shape { get; }
    public bool HasLineExtension => this == Oblique;

    public UnitsNet.Length Length(UnitsNet.Length letteringHeight) => letteringHeight * Proportion;
}
