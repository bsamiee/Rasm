using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DuplicateExtent {
    WholeCurves = (int)rhino_overlap_mode.whole_curves,
    Segments = (int)rhino_overlap_mode.segments,
    Partial = (int)rhino_overlap_mode.partial,
}

public sealed record DuplicateShapes(Seq<(int Object, bool Entire, Seq<ComponentIndex> Removed, Option<Curve> Replacement)> Changes) : Shapes {
    public override Seq<GeometryBase> Geometry => [.. Changes.Choose(static change => change.Replacement)];
}

public sealed record Duplicates(Plane Plane) : IOperation<Seq<GeometryBase>, DuplicateShapes> {
    private readonly record struct Change(int Object, bool Entire, Seq<ComponentIndex> Removed, Curve? Replacement);

    public DuplicateExtent Extent { get; init; }

    public Seq<GeometryBase> Locked { get; init; }

    public bool LockedExclusive { get; init; }

    public IO<DuplicateShapes> Run(Conditions conditions, Seq<GeometryBase> objects)
        => Calls.OnGeometry(objects + Locked, (
            from extent in IO.lift(Conversions.Known(Extent))
            from plane in IO.lift(Fault.Unless(Plane.IsValid, RhinoReason.Invalid, Plane))
            from token in cancelToken
            from result in IO.lift(static () => Native.Available).Bind(native => native
                ? Scopes.Captured(IO.lift(() => Read(conditions.Tolerances, objects, token)), static rows => rows.Map(static row => row.Replacement).AsEnumerable())
                : extent is DuplicateExtent.Partial
                    ? IO.fail<Seq<Change>>(Fault.Of(RhinoReason.Unavailable, extent))
                    : Managed(conditions.Tolerances, objects))
            from completed in token.Active
            from changes in Calls.Each(result.Map(row =>
                from valid in IO.lift(Conversions.Within(row.Object, objects.Count))
                from curve in Calls.Maybe(() => row.Replacement)
                select (row.Object, row.Entire, row.Removed, curve)))
            select new DuplicateShapes(changes)).BracketFail());

    private IO<Seq<Change>> Managed(Tolerances tolerances, Seq<GeometryBase> objects)
        => from answer in Scopes.Captured(() => (
                Indices: GeometryBase.GetOverlaps(objects, Plane, tolerances.Absolute, Extent is DuplicateExtent.WholeCurves, Locked, LockedExclusive,
                    out bool[] entire, out ComponentIndex[][] removed, out Curve[] replacements),
                Entire: entire, Removed: removed, Replacements: replacements), static made => made.Replacements ?? [])
           from replacements in IO.lift(Conversions.Required(answer.Replacements))
           from indices in IO.lift(Conversions.Required(answer.Indices, subject: nameof(GeometryBase.GetOverlaps)))
           from entire in IO.lift(Conversions.Required(answer.Entire))
           from removed in IO.lift(Conversions.Required(answer.Removed))
           from paired in IO.lift(Fault.Unless(indices.Length == entire.Length && indices.Length == removed.Length && indices.Length == replacements.Length,
               RhinoReason.Mismatched, (indices.Length, entire.Length, removed.Length, replacements.Length)))
           select toSeq(replacements).Map((replacement, at) => new Change(indices[at], entire[at], Conversions.Rows(removed[at]), replacement)).Strict();

    private unsafe Fin<Seq<Change>> Read(Tolerances tolerances, Seq<GeometryBase> objects, CancellationToken token) {
        nint[] pieces = [.. objects.Map(static piece => Interop.NativeGeometryConstPointer(piece))];
        nint[] locked = [.. Locked.Map(static piece => Interop.NativeGeometryConstPointer(piece))];
        return Native.Cancelable(cancellation => Native.GeometryRows<rhino_overlap_fate, Change>(
            (Extent, objects.Count), static (fate, geometry) => geometry.Traverse(value => Calls.Validated<Curve>(value, fate.@object)).As()
                .Map(curve => new Change(fate.@object, fate.entire,
                    LanguageExt.Seq.createRange(new ReadOnlySpan<ComponentIndex>(fate.segments, checked((int)fate.segment_count))), curve.ValueUnsafe())),
            fates => {
                fixed (nint* first = pieces)
                fixed (nint* held = locked) {
                    rhino_overlap options = new() {
                        plane = Plane,
                        tolerance = tolerances.Absolute,
                        locked = (ON_Geometry**)held,
                        locked_count = (nuint)locked.Length,
                        mode = (rhino_overlap_mode)Extent,
                        locked_alone = LockedExclusive,
                        cancellation = cancellation,
                    };
                    return ModelingNative.rhino_overlaps_read((ON_Geometry**)first, (nuint)pieces.Length, &options, *fates);
                }
            }, objects, Locked), token).BindFail(error => token.IsCancellationRequested ? Errors.Cancelled : error);
    }
}
