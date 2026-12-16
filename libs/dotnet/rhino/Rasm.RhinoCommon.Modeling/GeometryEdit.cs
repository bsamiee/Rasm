using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record GeometryEdit<T> : IOperation<T, Shapes<T>> where T : GeometryBase {
    public abstract Step<T> Stepped(Conditions conditions);

    public IO<Shapes<T>> Run(Conditions conditions, T subject) => new Recipe<T>(this).Run(conditions, subject);
}

public sealed record Recipe<T>(params Seq<GeometryEdit<T>> Steps) : IOperation<T, Shapes<T>> where T : GeometryBase {
    public IO<Shapes<T>> Run(Conditions conditions, T subject)
        => IO.lift(() => Steps.Map(edit => edit.Stepped(conditions)).Strict())
            .Bind(steps => EditStage.Geometry<T>().Apply(subject, steps))
            .Bind(edited => ReferenceEquals(edited, subject) ? Products.Copied(subject) : IO.pure(edited))
            .Map(static edited => new Shapes<T>(edited));
}
