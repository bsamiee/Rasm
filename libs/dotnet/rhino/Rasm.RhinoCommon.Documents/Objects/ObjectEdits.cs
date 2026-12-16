using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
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

[TypeShape(InferClosedTypePolymorphism = true)]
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
        => Each(doc, target, modes.IfNone(ObjectModes.Respected), (found, mode) => steps(found) switch {
            { IsEmpty: true } => None,
            var edits => Some(Live<T>(found).Bind(live => Staging<T>(doc).Apply(live, edits)
                .Bind(made => Products.Retained(live, IO.pure(made)))
                .Bind(made => Written(doc, found.Id, live, made, mode)))),
        });

    public static IO<Seq<(Guid Id, TResult Result)>> Edit<T, TResult>(
        RhinoDoc doc, ObjectTarget target, Func<RhinoObject, T, IO<(T Geometry, TResult Result)>> edit, Option<ObjectModes> modes = default) where T : GeometryBase
        => Each(doc, target, modes.IfNone(ObjectModes.Respected), (found, mode) => Some(
            from live in Live<T>(found)
            from edited in edit(found, live)
            from owned in Products.Retained(live, IO.pure(edited.Geometry))
            from prepared in Staging<T>(doc) switch {
                var stage when stage.Unchanged(live, owned) => IO.pure(live),
                var stage => Parented(doc, live, owned).Bind(staged => stage.Commit(live, staged)),
            }
            from written in Written(doc, found.Id, live, prepared, mode)
            select (written, edited.Result)));

    public static IO<Seq<Guid>> Attributes(
        RhinoDoc doc, ObjectTarget target, Func<RhinoObject, Seq<Step<ObjectAttributes>>> steps, Option<ObjectModes> modes = default)
        => Each(doc, target, modes.IfNone(ObjectModes.Respected), (found, mode) => steps(found) switch {
            { IsEmpty: true } => None,
            var edits => Some(new EditStage<ObjectAttributes>(
                    Copy: static held => Products.Transfer(held.Duplicate, IO.pure),
                    Unchanged: EditStage.Archived<ObjectAttributes>(static held => held.Duplicate()),
                    Commit: (held, staged) => Products.Accepted(() => doc.Objects.ModifyAttributes(found, staged, mode.Quiet)).Map(_ => held))
                .Apply(found.Attributes, edits)
                .Map(_ => found.Id)),
        });

    // --- [REMOVES]

    public static IO<Seq<Guid>> Remove(RhinoDoc doc, ObjectTarget target, Prune prune, Option<ObjectModes> modes = default)
        => target.Each(doc, found => prune.Switch(
            (Doc: doc, Found: found, Modes: modes.IfNone(ObjectModes.Respected)),
            delete: static held => held.Doc.Objects.Delete(held.Found, held.Modes.Quiet, held.Modes.Ignores),
            purge: static held => held.Modes.Admits(held.Doc, held.Found) && held.Doc.Objects.Purge(held.Found)));

    // --- [REPLACES]

    public static IO<Guid> Replace(RhinoDoc doc, Guid id, GeometryBase geometry, ObjectModes modes)
        => (geometry switch {
            Light light => Products.Accepted(() => doc.Lights.Modify(id, light)).Map(_ => id),
            _ => IO.lift(() => doc.Objects.Replace(id, geometry, modes.Ignores) || Typed(doc.Objects, id, geometry))
                .Bind(kept => kept ? IO.pure(id) : Readded(doc, id, geometry, modes)),
        }).OnMainThread;

    private static bool Typed(ObjectTable objects, Guid id, GeometryBase geometry)
        => geometry switch {
            Brep brep => objects.Replace(id, brep),
            Extrusion extrusion => objects.Replace(id, extrusion),
            Surface surface => objects.Replace(id, surface),
            SubD subd => objects.Replace(id, subd),
            Mesh mesh => objects.Replace(id, mesh),
            Curve curve => objects.Replace(id, curve),
            TextEntity text => objects.Replace(id, text),
            Leader leader => objects.Replace(id, leader),
            TextDot dot => objects.Replace(id, dot),
            Hatch hatch => objects.Replace(id, hatch),
            Point point => objects.Replace(id, point),
            PointCloud cloud => objects.Replace(id, cloud),
            _ => false,
        };

    private static IO<Guid> Readded(RhinoDoc doc, Guid id, GeometryBase geometry, ObjectModes modes)
        => Commits.Commit(doc, nameof(Replace),
                from found in IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id))
                from added in IO.lift(() => Conversions.Required(Conversions.Present(doc.Objects.Add(geometry, found.Attributes)), subject: id))
                from removed in Remove(doc, new ObjectTarget.Ids([id]), Prune.Delete, Some(modes))
                select added,
                Some<Redraw>(new Redraw.Silent()))
            .Map(static committed => committed.Value);

    private static IO<Seq<T>> Each<T>(RhinoDoc doc, ObjectTarget target, ObjectModes modes, Func<RhinoObject, ObjectModes, Option<IO<T>>> edit)
        => target.In(doc)
            .Map(found => found.Filter(held => modes.Admits(doc, held)).Choose(held => edit(held, modes).Map(run => (held.Id, Run: run))).Strict())
            .Bind(static rows => rows.Map(static (row, index) => (row.Id, row.Run, Index: index))
                .MapM(static row => row.Run.Bracket().MapFail(error => Fault.Of(RhinoReason.Declined, row.Id, row.Index, error))))
            .OnMainThread;

    private static IO<T> Live<T>(RhinoObject found) where T : GeometryBase => IO.lift(() => Conversions.Cast<T>(found.Geometry, found.Id));

    private static EditStage<T> Staging<T>(RhinoDoc doc) where T : GeometryBase
        => new(
            Copy: live => EditStage.Geometry<T>().Copy(live).Bind(staged => Parented(doc, live, staged)),
            Unchanged: static (live, staged) =>
                ReferenceEquals(live, staged) || (GeometryBase.GeometryEquals(live, staged) && EditStage.Archived<GeometryBase>(static held => held.Duplicate())(live, staged)),
            Commit: static (live, staged) => staged is AnnotationBase text
                ? when(text.TextIsWrapped, IO.lift(text.WrapText)).As().Map(_ => staged)
                : EditStage.Geometry<T>().Commit(live, staged));

    private static IO<Guid> Written<T>(RhinoDoc doc, Guid id, T live, T made, ObjectModes modes) where T : GeometryBase
        => ReferenceEquals(live, made) ? IO.pure(id) : Replace(doc, id, made, modes);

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
