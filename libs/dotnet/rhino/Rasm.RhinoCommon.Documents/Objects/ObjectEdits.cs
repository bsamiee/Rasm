using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Geometry.Intersect;
using Rhino.UI.Gumball;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ObjectModes {
    private ObjectModes(bool ignores) => Ignores = ignores;

    public static ObjectModes Respected { get; } = new(ignores: false);

    public static ObjectModes Ignored { get; } = new(ignores: true);

    internal bool Ignores { get; }

    public bool Quiet { get; init; } = true;

    internal bool Admits(RhinoDoc doc, RhinoObject found)
        => Ignores || (found.IsNormal && Optional(doc.Layers.FindIndex(found.Attributes.LayerIndex)).Exists(static layer => layer.IsVisible && !layer.IsLocked));
}

public closed record PlaneCut {
    public sealed record Curves : PlaneCut;

    public sealed record Slab(double Thickness) : PlaneCut;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ObjectEdits {

    // --- [ADDS]

    public static IO<Seq<Guid>> Add(RhinoDoc doc, Seq<GeometryPair> members, Option<HistoryRecord> history = default, bool reference = false)
        => GeometryPair.WithAttributes(doc.CreateDefaultAttributes, members, (geometries, attributes) => IO.lift(() => geometries.Zip(attributes)
                .Map(static (row, index) => (row.First, row.Second, Index: index))
                .MapM(row => Conversions.Required(Conversions.Present(doc.Objects.Add(row.First, row.Second, history.ValueUnsafe(), reference)), row.Index))))
            .OnMainThread;

    // --- [EDITS]

    public static IO<Seq<Guid>> Edit<T>(RhinoDoc doc, ObjectTarget target, Func<RhinoObject, Seq<Step<T>>> steps, Option<ObjectModes> modes = default) where T : GeometryBase
        => Each<Unit>(doc, target, modes.IfNone(ObjectModes.Respected), (found, mode) => steps(found) switch {
            { IsEmpty: true } => None,
            var edits => Some(Live<T>(found).Bind(live => Replacing<T>(doc, found.Id, mode).Apply(live, edits)).Map(static _ => unit)),
        }).Map(static edited => edited.Map(static row => row.Id));

    public static IO<Seq<(Guid Id, TResult Result)>> Edit<T, TResult>(
        RhinoDoc doc, ObjectTarget target, Func<RhinoObject, T, IO<(T Geometry, TResult Result)>> edit, Option<ObjectModes> modes = default) where T : GeometryBase
        => Each<TResult>(doc, target, modes.IfNone(ObjectModes.Respected), (found, mode) => Some(
            from live in Live<T>(found)
            from edited in edit(found, live)
            from owned in Products.Retained(live, IO.pure(edited.Geometry))
            from replaced in Replacing<T>(doc, found.Id, mode) switch {
                var stage when stage.Unchanged(live, owned) => IO.pure(live),
                var stage => Parented(doc, live, owned).Bind(prepared => stage.Commit(live, prepared)),
            }
            select edited.Result));

    public static IO<Seq<Guid>> Attributes(
        RhinoDoc doc, ObjectTarget target, Func<RhinoObject, Seq<Step<ObjectAttributes>>> steps, Option<ObjectModes> modes = default)
        => Each<Unit>(doc, target, modes.IfNone(ObjectModes.Respected), (found, mode) => steps(found) switch {
            { IsEmpty: true } => None,
            var edits => Some(new EditStage<ObjectAttributes>(
                    Copy: static held => Products.Transfer(held.Duplicate, IO.pure),
                    Unchanged: EditStage.Archived<ObjectAttributes>(static held => held.Duplicate()),
                    Commit: (held, staged) => Products.Accepted(() => doc.Objects.ModifyAttributes(found, staged, mode.Quiet)).Map(_ => held))
                .Apply(found.Attributes, edits)
                .Map(static _ => unit)),
        }).Map(static edited => edited.Map(static row => row.Id));

    private static IO<Seq<(Guid Id, TResult Result)>> Each<TResult>(
        RhinoDoc doc, ObjectTarget target, ObjectModes modes, Func<RhinoObject, ObjectModes, Option<IO<TResult>>> edit)
        => target.In(doc)
            .Map(found => found.Filter(held => modes.Admits(doc, held)).Choose(held => edit(held, modes).Map(run => (held.Id, Run: run))).Strict())
            .Bind(static rows => rows.Map(static (row, index) => (row.Id, row.Run, Index: index))
                .MapM(static row => row.Run.Bracket().Map(result => (row.Id, Result: result)).MapFail(error => Fault.Of(RhinoReason.Declined, row.Id, row.Index, error))))
            .OnMainThread;

    private static IO<T> Live<T>(RhinoObject found) where T : GeometryBase => IO.lift(() => Conversions.Cast<T>(found.Geometry, found.Id));

    private static EditStage<T> Replacing<T>(RhinoDoc doc, Guid id, ObjectModes modes) where T : GeometryBase
        => new(
            Copy: live => EditStage.Geometry<T>().Copy(live).Bind(staged => Parented(doc, live, staged)),
            Unchanged: static (live, staged) =>
                ReferenceEquals(live, staged) || (GeometryBase.GeometryEquals(live, staged) && EditStage.Archived<GeometryBase>(static held => held.Duplicate())(live, staged)),
            Commit: (live, staged) =>
                (staged is AnnotationBase text ? when(text.TextIsWrapped, IO.lift(text.WrapText)).As() : EditStage.Geometry<T>().Commit(live, staged).Map(unit))
                >> Products.Accepted(() => staged is Light light ? doc.Lights.Modify(id, light) : doc.Objects.Replace(id, staged, modes.Ignores)).Map(_ => live));

    private static IO<T> Parented<T>(RhinoDoc doc, T live, T staged) where T : GeometryBase
        => (live, staged) switch {
            (AnnotationBase annotation, AnnotationBase copy) => DimensionStyles.Parent(doc, annotation).Bind(parent => IO.lift(() => copy.ParentDimensionStyle = parent)).Map(_ => staged),
            _ => IO.pure(staged),
        };

    // --- [SECTIONS]

    public static IO<Seq<GeometryPair>> Sections(RhinoDoc doc, ObjectTarget target, Plane plane, string name, PlaneCut cut)
        => (from tolerances in Tolerances.Read(doc)
            from found in target.In(doc)
            from pieces in found.MapM(source =>
                from made in Products.Of(() => cut switch {
                    PlaneCut.Curves => (source.CreateSections(plane, name, tolerances.Absolute, out ObjectAttributes[] rows), rows),
                    PlaneCut.Slab slab => (source.CreateSlices(plane, name, slab.Thickness, tolerances.Absolute, out ObjectAttributes[] rows), rows),
                })
                from geometry in Products.Acquired(IO.pure(toSeq(made.Value)))
                from attributes in Products.Acquired(IO.pure(toSeq(made.Out)))
                select geometry.Zip(attributes, static (shape, style) => new GeometryPair(shape, Some(style))).Strict())
            select pieces.Flatten().Strict()).OnMainThread;

    // --- [INTERFERENCES]

    public static IO<Seq<MeshInterference>> Interferences(
        RhinoDoc doc, ObjectTarget first, ObjectTarget second, double distance, MeshType meshType, MeshingParameters parameters)
        => (from setA in first.In(doc)
            from setB in second.In(doc)
            from found in IO.lift(() => toSeq(MeshClash.Search(setA, setB, distance, meshType, parameters)).Filter(static clash => Conversions.Present(clash.IndexA).IsSome).Strict())
            select found).OnMainThread;

    // --- [FACTS]

    extension(RhinoObject o) {
        public Option<GumballFrame> GumballFrame => Conversions.Present(o.TryGetGumballFrame(out GumballFrame frame), frame);

        public Option<GumballFrame> AlignedGumballFrame => Conversions.Present(o.TryGetGumballFrameForCurrentAlignment(out GumballFrame frame), frame);

        public Option<Transform> DynamicTransform
            => (o.HasDynamicTransform, o.GetDynamicTransform(out Transform dragged)) switch {
                (true, _) => Some(dragged),
                (false, _) => None,
            };

        public Option<bool> Closed
            => (o.ShortDescriptionWithClosedStatus(prepend: false, plural: false, out int status), status) switch {
                (_, 0) => None,
                (_, var closed) => Some(closed is 2),
            };

        public IO<string> Description() => use(static () => new TextLog()).Bind(log => IO.lift(() => o.Description(log)).Map(_ => log.ToString())).Bracket();
    }
}
