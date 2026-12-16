using Eto.Forms;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Display;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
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

    internal override Fin<Type> Host<TMarker>()
        => toSeq(Modifiers.GroupBy(static modifier => modifier.Key)).Filter(static group => group.Skip(1).Any())
            .Map(static group => (Error)Fault.Of(RhinoReason.Repeated, group.Key)).Strict() switch {
                { IsEmpty: true } => typeof(ParameterHost<TMarker, T>),
                var errors => Error.Many(errors),
            };
}

public sealed record Picking<T>(IO<Option<T>> One) where T : notnull {
    public Option<IO<Seq<T>>> Many { get; init; }
    public Option<(Nomen Nomen, IO<Seq<T>> Pick)> Related { get; init; }

    internal IO<Seq<T>> Items
        => Many.IfNone(() => +Monad.recur(Seq<T>(), items => One.Map(found => found.Match(
            Some: value => Next.Loop<Seq<T>, Seq<T>>(items.Add(value)),
            None: () => Next.Done<Seq<T>, Seq<T>>(items)))));
}

public sealed record ParameterModifier<T>(GrasshopperIO.Name Key, Nomen Nomen, IIcon Icon, Func<Tree<T>, IO<Tree<T>>> Apply) where T : notnull;

public sealed record Grip<T>(Func<T, BoundingBox> Bounds, Func<T, DragRay, Option<Point3d>> Hit, Func<T, Point3d, Vector3d, T> Drag) where T : notnull {
    public PointKind Kind { get; init; } = PointKind.Active;

    internal DragHit? Nearest(IDragAware owner, Tree<T> tree, DragRay ray, Func<MetaData, bool> hidden)
        => toSeq(tree.Paths.Forwards)
            .Map((path, twig) => toSeq(tree.Twigs[twig].Pears).Choose((index, pear) => Optional(pear)
                .Filter(held => !hidden(held.Meta))
                .Bind(held => Hit(held.Item, ray))
                .Map(point => ray.CreateHitAt(owner, point, new Site(path, index), Kind))))
            .Bind(static hits => hits)
            .MinBy(static candidate => candidate.Separation);

    internal Option<Tree<T>> Moved(Tree<T> tree, DragHit hit, Vector3d motion)
        => hit.Site.Item >= 0 && tree.IsCoincidentWith(hit.Site)
            ? Optional(tree.Pears[hit.Site]).Map(pear => tree.WithSite(hit.Site, pear.WithItem(Drag(pear.Item, hit.PointOnShape, motion))))
            : None;
}

public sealed record PinDefinition<T>(Guid Id, T Fallback) : ObjectDefinition(Id) where T : notnull {
    internal override Fin<Type> Host<TMarker>() => typeof(PinHost<TMarker, T>);
}
