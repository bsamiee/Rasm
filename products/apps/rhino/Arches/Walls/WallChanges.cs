using System.Runtime.CompilerServices;
using Rhino;

namespace Arches.Walls;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record WallChanges {
    private static readonly ConditionalWeakTable<RhinoDoc, Atom<WallChanges>> s_documents = [];

    public HashSet<Guid> Touched { get; private init; }
    public HashSet<Guid> Unsettled { get; private init; }

    public static Atom<WallChanges> In(RhinoDoc doc) => s_documents.GetValue(doc, static _ => Atom(new WallChanges()));

    public Option<WallChanges> Changed(Seq<Guid> walls)
        => walls.IsEmpty && Unsettled.IsEmpty ? None : Some(this with { Touched = Touched.TryAddRange(walls).TryAddRange(Unsettled), Unsettled = [] });

    public Option<WallChanges> Reverted(Seq<Guid> walls)
        => walls.IsEmpty ? None : Some(this with { Unsettled = Unsettled.TryAddRange(walls) });

    public WallChanges Settled(Seq<Guid> walls) => this with { Touched = Touched.RemoveRange(walls), Unsettled = Unsettled.RemoveRange(walls) };
}
