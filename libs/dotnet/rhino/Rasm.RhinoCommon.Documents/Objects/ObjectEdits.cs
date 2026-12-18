using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Telemetry;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ObjectEdits {

    // --- [ADDS]

    public static IO<Seq<Guid>> Add(RhinoDoc doc, Seq<GeometryPair> members, Option<HistoryRecord> history = default, Option<RowOrigin> origin = default) {
        bool reference = origin.Exists(static held => held == RowOrigin.Reference);
        IO<Seq<Guid>> additions = EditTransaction.Run(transaction =>
            members.Map(static (member, index) => (Member: member, Index: index)).MapM(row =>
                GeometryPair.WithAttributes(doc.CreateDefaultAttributes, row.Member.Attributes, attributes => {
                    IO<Guid> write = IO.lift(() => Conversions.Present(doc.Objects.Add(row.Member.Geometry, attributes, history.ValueUnsafe(), reference))
                        .ToFin(Fault.Of(RhinoReason.Declined, row.Member.Geometry.ObjectType, row.Index)))
                        .MapFail(error => error.HasException<NotImplementedException>() || error.HasException<NotSupportedException>()
                            ? Fault.Of(RhinoReason.Unsupported, row.Member.Geometry.ObjectType, row.Index, error)
                            : error);
                    return transaction.Apply(write, id => IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id))
                        .Bind(found => Calls.Accepted(() => doc.Objects.Delete(found, quiet: true, ignoreModes: true))));
                })));
        return Commits.Commit(doc, nameof(Add), additions, new Redraw.Silent())
            .Map(static committed => committed.Value)
            .OnMainThread;
    }

    // --- [EDITS]

    public static IO<Seq<Guid>> Edit<T>(RhinoDoc doc, ObjectTarget target, Func<RhinoObject, Seq<Step<T>>> steps, Option<ObjectModes> modes = default) where T : GeometryBase
        => Each(doc, target, modes, (found, mode) => steps(found) switch {
            { IsEmpty: true } => None,
            var edits => Some(
                from live in IO.lift(() => Conversions.Cast<T>(found.Geometry, found.Id))
                from made in Scopes.Retained(live, Staging<T>(doc).Apply(live, edits))
                from written in ReferenceEquals(live, made) ? IO.pure(found.Id) : Replace(doc, found.Id, made, mode)
                select written),
        });

    public static IO<Seq<(Guid Id, TResult Result)>> Edit<T, TResult>(
        RhinoDoc doc, ObjectTarget target, Func<RhinoObject, T, IO<(T Geometry, TResult Result)>> edit, Option<ObjectModes> modes = default) where T : GeometryBase
        => Each(doc, target, modes, (found, mode) => Some(
            from live in IO.lift(() => Conversions.Cast<T>(found.Geometry, found.Id))
            from edited in Scopes.Acquired(edit(found, live), result => ReferenceEquals(live, result.Geometry)
                ? unitIO
                : IO.lift(() => Calls.Disposed(Seq(result.Geometry))))
            let owned = edited.Geometry
            let stage = Staging<T>(doc)
            from written in stage.Unchanged(live, owned)
                ? IO.pure(found.Id)
                : Parented(doc, live, owned).Bind(staged => stage.Commit(live, staged)).Bind(made => Replace(doc, found.Id, made, mode))
            select (Id: written, edited.Result)));

    public static IO<Seq<Guid>> Attributes(
        RhinoDoc doc, ObjectTarget target, Func<RhinoObject, Seq<Step<ObjectAttributes>>> steps, Option<ObjectModes> modes = default)
        => Each(doc, target, modes, (found, mode) => steps(found) switch {
            { IsEmpty: true } => None,
            var edits => Some(new EditStage<ObjectAttributes>(
                    Copy: static held => IO.lift(() => Conversions.Required(held.Duplicate(), subject: held.ObjectId)),
                    Unchanged: EditStage.Archived<ObjectAttributes>(static held => held.Duplicate()),
                    Commit: (held, staged) => Calls.Accepted(() => doc.Objects.ModifyAttributes(found, staged, mode.Quiet)).Map(_ => held))
                .Apply(found.Attributes, edits)
                .Map(_ => found.Id)),
        });

    private static IO<Seq<T>> Each<T>(RhinoDoc doc, ObjectTarget target, Option<ObjectModes> modes, Func<RhinoObject, ObjectModes, Option<IO<T>>> edit,
        [CallerMemberName] string operation = "") {
        ObjectModes mode = modes.IfNone(ObjectModes.Respected);
        return target.In(doc)
            .Map(found => found.Map(static (item, index) => (Object: item, Index: index))
                .Filter(row => mode.Admits(doc, row.Object))
                .Choose(row => edit(row.Object, mode).Map(run => (row.Object.Id, row.Index, Run: run))).Strict())
            .Bind(rows => rows.IsEmpty ? IO.pure(Seq<T>()) : Commits.Commit(doc, operation,
                rows.MapM(static row => row.Run.Bracket().MapFail(error => Error.Many(error.FoldM(leaf => Seq(
                    leaf is { IsExceptional: true } or { IsCancellation: true }
                        ? leaf
                        : new Fault<RhinoReason>(row.Id, leaf is Fault<RhinoReason> fault ? fault.Reason : None, row.Index, leaf))).As()))),
                new Redraw.Silent()).Map(static applied => applied.Value))
            .OnMainThread;
    }

    // --- [REMOVES]

    public static IO<Seq<Guid>> Remove(RhinoDoc doc, ObjectTarget target, Prune prune, Option<ObjectModes> modes = default) {
        ObjectModes mode = modes.IfNone(ObjectModes.Respected);
        return prune.Switch(
            (Doc: doc, Target: target, Mode: mode),
            delete: static state => Commits.Commit(state.Doc, nameof(Remove),
                state.Target.Each(state.Doc, found => state.Doc.Objects.Delete(found, state.Mode.Quiet, state.Mode.Ignores)),
                new Redraw.Silent()).Map(static applied => applied.Value),
            purge: static state => state.Target.Each(state.Doc, found => state.Mode.Admits(state.Doc, found) && state.Doc.Objects.Purge(found)));
    }

    // --- [REPLACES]

    public static IO<Guid> Replace(RhinoDoc doc, Guid id, GeometryBase geometry, ObjectModes modes)
        => (from found in IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id))
            from admitted in IO.lift(() => Fault.Unless(modes.Admits(doc, found), RhinoReason.Declined, id))
            from written in geometry switch {
                Light light => IO.lift(() => Fault.Unless(doc.Lights.Modify(id, light), RhinoReason.Declined, id)).Map(_ => id),
                _ when doc.Objects.Replace(id, geometry, modes.Ignores) || Typed(doc.Objects, id, geometry) => IO.pure(id),
                _ => Readded(doc, found, geometry, modes),
            }
            select written).OnMainThread;

    private static IO<Guid> Readded(RhinoDoc doc, RhinoObject original, GeometryBase geometry, ObjectModes modes) {
        Guid id = original.Id;
        IO<Unit> Remove(RhinoObject item, bool ignoreModes)
            => IO.lift(() => Fault.Unless(doc.Objects.Delete(item, modes.Quiet, ignoreModes), RhinoReason.Declined, item.Id));

        IO<Unit> Discard(Guid replacement)
            => IO.lift(() => Conversions.Required(doc.Objects.FindId(replacement), subject: replacement)).Bind(item => Remove(item, ignoreModes: true));

        IO<Guid> replace = from added in Add(doc, [new GeometryPair(geometry, Some(original.Attributes))])
                           from replacement in IO.lift(added.Head.ToFin(Fault.Of(RhinoReason.Missing, id)))
                           from removed in Remove(original, modes.Ignores) | @catch(error => Discard(replacement)
                               .MapFail(failure => Error.Many(Seq(error, failure))) >> IO.fail<Unit>(error))
                           select replacement;
        return Commits.Commit(doc, nameof(Replace), replace, new Redraw.Silent()).Map(static committed => committed.Value);
    }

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

    private static EditStage<T> Staging<T>(RhinoDoc doc) where T : GeometryBase {
        EditStage<T> stage = EditStage.Geometry<T>();
        return stage with {
            Copy = live => Scopes.Transfer(stage.Copy(live), staged => Parented(doc, live, staged)),
            Unchanged = static (live, staged) => ReferenceEquals(live, staged) ||
                (GeometryBase.GeometryEquals(live, staged) && EditStage.Archived<GeometryBase>(static held => held.Duplicate())(live, staged)),
            Commit = (live, staged) => staged is AnnotationBase { TextIsWrapped: true } text
                ? IO.lift(text.WrapText).Bind(_ => stage.Commit(live, staged))
                : stage.Commit(live, staged),
        };
    }

    private static IO<T> Parented<T>(RhinoDoc doc, T live, T staged) where T : GeometryBase
        => (live, staged) switch {
            (AnnotationBase annotation, AnnotationBase copy)
                => DimensionStyles.Parent(doc, annotation).Bind(parent => IO.lift(() => copy.ParentDimensionStyle = parent)).Map(_ => staged),
            _ => IO.pure(staged),
        };

    // --- [SECTIONS]

    public static IO<Seq<GeometryPair>> Sections(RhinoDoc doc, ObjectTarget target, Plane plane, string name, Option<double> thickness = default)
        => IO.env.Bind(IO<Seq<GeometryPair>> (EnvIO scope) => (
            from tolerances in Tolerances.Read(doc)
            from found in target.In(doc)
            from active in when(thickness.IsNone, iff(RhinoApp.IsRunningHeadless,
                Scopes.Changed(static () => RhinoDoc.ActiveDoc, static current => RhinoDoc.ActiveDoc = current, doc),
                IO.lift(() => Fault.Unless(RhinoDoc.ActiveDoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber, RhinoReason.Unavailable, doc.RuntimeSerialNumber)))).As()
            from pieces in found.MapM(source => Section(source, plane, name, thickness, tolerances.Absolute)).Scoped(Some(scope))
            select pieces.Flatten().Strict()).Bracket()).OnMainThread;

    private static IO<Seq<GeometryPair>> Section(RhinoObject source, Plane plane, string name, Option<double> thickness, double tolerance)
        => from made in Calls.Of(() => thickness.Match(
               Some: width => (source.CreateSlices(plane, name, width, tolerance, out ObjectAttributes[] rows), rows),
               None: () => (source.CreateSections(plane, name, tolerance, out ObjectAttributes[] rows), rows)))
           from geometry in Scopes.Acquired(IO.pure(toSeq(made.Value)))
           from attributes in Scopes.Acquired(IO.pure(toSeq(made.Out)))
           from paired in IO.lift(() => Fault.Unless(geometry.Count == attributes.Count, RhinoReason.Mismatched, (source.Id, geometry.Count, attributes.Count)))
           select geometry.Zip(attributes, static (shape, style) => new GeometryPair(shape, Some(style))).Strict();

    // --- [INTERFERENCES]

    public static IO<Seq<MeshInterference>> Interferences(
        RhinoDoc doc, ObjectTarget first, ObjectTarget second, double distance, MeshType meshType, MeshingParameters parameters)
        => (from setA in first.In(doc)
            from setB in first == second ? IO.pure(setA) : second.In(doc)
            from found in IO.lift(() => toSeq(MeshClash.Search(setA, setB, distance, meshType, parameters))
                .Filter(static clash => Conversions.Present(clash.IndexA).IsSome).Strict())
            select found).OnMainThread;

    // --- [FACTS]

    extension(RhinoObject o) {
        public Option<GumballFrame> GumballFrame => Conversions.Present(o.TryGetGumballFrame(out GumballFrame frame), frame);

        public Option<GumballFrame> AlignedGumballFrame => Conversions.Present(o.TryGetGumballFrameForCurrentAlignment(out GumballFrame frame), frame);

        public Option<Transform> DynamicTransform => Conversions.Present(o.GetDynamicTransform(out Transform dragged), dragged);

        public Option<bool> Closed
            => (o.ShortDescriptionWithClosedStatus(prepend: false, plural: false, out int status), status) switch {
                (_, 1) => false,
                (_, 2) => true,
                _ => None,
            };

        public IO<string> Description() => use(static () => new TextLog()).Bind(log => IO.lift(() => o.Description(log)).Map(_ => log.ToString())).Bracket();
    }
}
