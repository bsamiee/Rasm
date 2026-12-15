using Eto.Forms;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
using GrasshopperIO;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.RhinoCommon.Documents;

namespace Rasm.Grasshopper.Parameters;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ParameterDefinition<T>(Guid Id) : ObjectDefinition(Id) where T : notnull {
    public Access Access { get; init; } = Access.Item;
    public Seq<Preset<T>> Presets { get; init; }
    public Option<Func<Parameter<T>, Control>> Control { get; init; }
    public Option<Picking<T>> Picking { get; init; }
    public Seq<ParameterModifier<T>> Modifiers { get; init; }
    public Option<Grip<T>> Grip { get; init; }
    public Func<Tree<T>, IO<Tree<T>>> Collected { get; init; } = static tree => IO.pure(tree);
    public Option<Action<Tree<T>, DisplayBag, CancellationToken>> Display { get; init; }
    public Func<Bake, Option<Bake>> Bakes { get; init; } = static bake => Some(bake);

    internal override Fin<Type> Host(Type marker)
        => Try.lift(() => typeof(ParameterHost<,>).MakeGenericType(marker, typeof(T))).Run().MapFail(inner => Fault.Of(RhinoReason.Mismatched, marker, inner: inner));
}

public sealed record Picking<T>(IO<Option<T>> One) where T : notnull {
    public Option<IO<Seq<T>>> Many { get; init; }
    public Option<(Nomen Nomen, IO<Seq<T>> Pick)> Related { get; init; }
}

public sealed record ParameterModifier<T>(Name Key, Nomen Nomen, IIcon Icon, Func<Tree<T>, IO<Tree<T>>> Apply) where T : notnull;

public sealed record Grip<T>(Func<T, BoundingBox> Bounds, Func<T, DragRay, Option<Point3d>> Hit, Func<T, Point3d, Vector3d, T> Drag) where T : notnull {
    public PointKind Kind { get; init; } = PointKind.Active;
}

public sealed record PinDefinition<T>(Guid Id, T Fallback) : ObjectDefinition(Id) where T : notnull {
    internal override Fin<Type> Host(Type marker)
        => Try.lift(() => typeof(PinHost<,>).MakeGenericType(marker, typeof(T))).Run().MapFail(inner => Fault.Of(RhinoReason.Mismatched, marker, inner: inner));
}
