using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TextOutlines(string Content, string Font, double Height) : IOperation<Plane, Shapes<Curve>> {
    public System.Drawing.FontStyle Style { get; init; }

    public bool CloseLoops { get; init; }

    public double SmallCaps { get; init; } = 1d;

    public IO<Shapes<Curve>> Run(Conditions conditions, Plane frame)
        => IO.lift(Fault.Unless(frame.IsValid, RhinoReason.Invalid, frame))
            .Bind(_ => Calls.Many(() => Curve.CreateTextOutlines(Content, Font, Height, (int)Style, CloseLoops, frame, SmallCaps, conditions.Tolerances.Absolute)))
            .Map(static outlines => new Shapes<Curve>(outlines));
}
