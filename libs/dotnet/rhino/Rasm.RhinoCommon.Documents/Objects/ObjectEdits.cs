using System.Runtime.CompilerServices;
using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Geometry.Intersect;
using Rhino.Render;
using Rhino.Runtime;
using Rhino.UI.Gumball;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ObjectModes {
    public static ObjectModes Respected { get; } = new(ignores: false);

    public static ObjectModes Ignored { get; } = new(ignores: true);

    internal bool Ignores { get; }

    public bool Quiet { get; init; } = true;

    private ObjectModes(bool ignores) => Ignores = ignores;

    internal bool Admits(RhinoDoc doc, RhinoObject found)
        => Ignores || (found.IsNormal && Optional(doc.Layers.FindIndex(found.Attributes.LayerIndex)).Exists(static layer => layer.IsVisible && !layer.IsLocked));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class ObjectEdits {

    // --- [LIFECYCLE]

    public static IO<Seq<Guid>> Add(RhinoDoc doc, Seq<GeometryPair> members, Option<HistoryRecord> history = default, bool reference = false) {
        HistoryRecord? record = history.ValueUnsafe();
        return Commits.Write(doc,
            EditTransaction.Run(transaction => members.Map(static (member, index) => (Member: member, Index: index)).MapM(row =>
                GeometryPair.WithAttributes(doc.CreateDefaultAttributes, row.Member.Attributes, attributes => {
                    IO<Guid> write = IO.lift(() => Conversions.Present(doc.Objects.Add(row.Member.Geometry, attributes, record, reference))
                        .ToFin(Fault.Of(RhinoReason.Declined, row.Member.Geometry.ObjectType, row.Index)))
                        .MapFail(error => error.HasException<NotImplementedException>() || error.HasException<NotSupportedException>()
                            ? Fault.Of(RhinoReason.Unsupported, row.Member.Geometry.ObjectType, row.Index, error)
                            : error);
                    return reference
                        ? transaction.Apply(write, id => IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id))
                            .Bind(found => Calls.Accepted(() => doc.Objects.Delete(found, quiet: true, ignoreModes: true))))
                        : write;
                }))));
    }

    public static IO<Seq<Guid>> Remove(RhinoDoc doc, ObjectTarget target, Prune prune, Option<ObjectModes> modes = default) {
        ObjectModes mode = modes.IfNone(ObjectModes.Respected);
        return prune.Switch(
            (Doc: doc, Target: target, Mode: mode),
            delete: static state => Commits.Write(state.Doc,
                state.Target.Each(state.Doc, found => state.Doc.Objects.Delete(found, state.Mode.Quiet, state.Mode.Ignores))),
            purge: static state => Purge(state.Doc, state.Target, Some(state.Mode)).Bind(static outcomes => IO.lift(
                outcomes.Traverse(static row => row.Outcome.Map(_ => row.Id)).As()
                    .MapFail(error => outcomes.Exists(static row => row.Outcome.IsSucc) ? Fault.Of(RhinoReason.Unfinished, outcomes, inner: error) : error))));
    }

    public static IO<Seq<(Guid Id, Fin<Unit> Outcome)>> Purge(RhinoDoc doc, ObjectTarget target, Option<ObjectModes> modes = default) {
        ObjectModes mode = modes.IfNone(ObjectModes.Respected);
        return target.In(doc).Map(found => found.Map(static item => (Item: item, item.Id)).Strict().Map((row, index) => (
            row.Id, Outcome: Fault.Unless(!row.Item.IsReference && mode.Admits(doc, row.Item) && doc.Objects.Purge(row.Item), RhinoReason.Declined, row.Id, index)))
            .Strict()).OnMainThread;
    }

    // --- [EDITS]

    public static IO<Seq<Guid>> Edit<T>(
        RhinoDoc doc, ObjectTarget target, Func<RhinoObject, Seq<Step<T>>> steps, Option<ObjectModes> modes = default, bool preserveGrips = false) where T : GeometryBase
        => Each(doc, target, modes, (found, mode) => steps(found) switch {
            { IsEmpty: true } => None,
            var edits => Some(
                from live in IO.lift(() => Conversions.Cast<T>(found.Geometry, found.Id))
                from made in Scopes.Retained(live, Staging<T>(doc).Apply(live, edits))
                from written in ReferenceEquals(live, made) ? IO.pure(found.Id) : Rewritten(doc, found, made, mode, preserveGrips)
                select written),
        });

    public static IO<Seq<(Guid Id, TResult Result)>> Edit<T, TResult>(
        RhinoDoc doc, ObjectTarget target, Func<RhinoObject, T, IO<(T Geometry, TResult Result)>> edit, Option<ObjectModes> modes = default, bool preserveGrips = false) where T : GeometryBase
        => Each(doc, target, modes, (found, mode) => Some(
            from live in IO.lift(() => Conversions.Cast<T>(found.Geometry, found.Id))
            from edited in Scopes.Acquired(edit(found, live), result => ReferenceEquals(live, result.Geometry)
                ? unitIO
                : IO.lift(() => Calls.Disposed(Seq(result.Geometry))))
            let owned = edited.Geometry
            let stage = Staging<T>(doc)
            from written in stage.Unchanged(live, owned)
                ? IO.pure(found.Id)
                : Parented(doc, live, owned).Bind(staged => stage.Commit(live, staged)).Bind(made => Rewritten(doc, found, made, mode, preserveGrips))
            select (Id: written, edited.Result)));

    public static IO<Seq<Guid>> Attributes(
        RhinoDoc doc, ObjectTarget target, Func<RhinoObject, Seq<Step<ObjectAttributes>>> steps, Option<ObjectModes> modes = default)
        => Each(doc, target, modes, (found, mode) => steps(found) switch {
            { IsEmpty: true } => None,
            var edits => Some(new EditStage<ObjectAttributes>(
                    Copy: static held => IO.lift(() => Conversions.Required(held.Duplicate(), subject: held.ObjectId)),
                    Unchanged: ComponentContent.Same,
                    Commit: (held, staged) => Calls.Accepted(() => doc.Objects.ModifyAttributes(found, staged, mode.Quiet)).Map(_ => held))
                .Apply(found.Attributes, edits)
                .Map(_ => found.Id)),
        });

    private static IO<Guid> Rewritten(RhinoDoc doc, RhinoObject found, GeometryBase made, ObjectModes modes, bool preserveGrips)
        => IO.lift(() => Current(doc, ObjectRevision.Of(found))).Bind(_ => Replace(doc, found.Id, made, modes, preserveGrips));

    private static Fin<RhinoObject> Current(RhinoDoc doc, ObjectRevision held)
        => from live in Conversions.Required(doc.Objects.FindId(held.Id), subject: held.Id)
           from same in Fault.Unless(live.RuntimeSerialNumber == held.RuntimeSerialNumber, RhinoReason.Mismatched, held.Id)
           select live;

    private static Error Located(Guid id, int index, Error error)
        => Error.Many(error.FoldM(leaf => Seq(leaf is { IsExceptional: true } or { IsCancellation: true }
            ? leaf
            : new Fault<RhinoReason>(id, leaf is Fault<RhinoReason> fault ? fault.Reason : None, index, leaf))).As());

    private static IO<Seq<T>> Each<T>(RhinoDoc doc, ObjectTarget target, Option<ObjectModes> modes, Func<RhinoObject, ObjectModes, Option<IO<T>>> edit,
        [CallerMemberName] string operation = "") {
        ObjectModes mode = modes.IfNone(ObjectModes.Respected);
        return target.In(doc)
            .Map(found => found.Map(static (item, index) => (Object: item, Index: index))
                .Filter(row => mode.Admits(doc, row.Object))
                .Choose(row => edit(row.Object, mode).Map(run => (row.Object.Id, row.Index, Run: run))).Strict())
            .Bind(rows => rows.IsEmpty ? IO.pure(Seq<T>()) : Commits.Write(doc,
                EditTransaction.Keep(doc, rows.Map(static row => row.Id)) >> rows.MapM(static row => row.Run.Bracket().MapFail(error => Located(row.Id, row.Index, error))),
                operation: operation))
            .OnMainThread;
    }

    public static IO<Guid> Replace(RhinoDoc doc, Guid id, GeometryBase geometry, ObjectModes modes, bool preserveGrips = false)
        => (from found in IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id))
            from editable in IO.lift(() => Fault.Unless(!found.IsReference && modes.Admits(doc, found), RhinoReason.Declined, id))
            from written in geometry switch {
                Light light => IO.lift(() => Fault.Unless(doc.Lights.Modify(id, light), RhinoReason.Declined, id)).Map(_ => id),
                _ => (preserveGrips && Native.Available
                        ? IO.lift(() => Native.Value<byte>(id, _ => DocumentNative.rhino_object_replace_keep_grips(
                            doc.RuntimeSerialNumber, id, (void*)Interop.NativeGeometryConstPointer(geometry), modes.Ignores, keep_grips: true), geometry)).Map(unit)
                        : Calls.Accepted(() => doc.Objects.Replace(id, geometry, modes.Ignores)))
                    .Map(_ => id)
                    | @catch(static error => error.Only(RhinoReason.Declined), _ => Calls.Accepted(() => geometry switch {
                        Brep brep => doc.Objects.Replace(id, brep),
                        Extrusion extrusion => doc.Objects.Replace(id, extrusion),
                        Surface surface => doc.Objects.Replace(id, surface),
                        SubD subd => doc.Objects.Replace(id, subd),
                        Mesh mesh => doc.Objects.Replace(id, mesh),
                        Curve curve => doc.Objects.Replace(id, curve),
                        TextEntity text => doc.Objects.Replace(id, text),
                        Leader leader => doc.Objects.Replace(id, leader),
                        TextDot dot => doc.Objects.Replace(id, dot),
                        Hatch hatch => doc.Objects.Replace(id, hatch),
                        Point point => doc.Objects.Replace(id, point),
                        PointCloud cloud => doc.Objects.Replace(id, cloud),
                        _ => false,
                    }).Map(_ => id))
                    | @catch(static error => error.Only(RhinoReason.Declined), _ => Readded(doc, found, geometry, modes)),
            }
            select written).OnMainThread;

    private static IO<Guid> Readded(RhinoDoc doc, RhinoObject found, GeometryBase geometry, ObjectModes modes)
        => Commits.Write(doc,
            (from attributes in Scopes.Acquired(Calls.Of(found.Attributes.Duplicate))
             from deleted in Calls.Accepted(() => doc.Objects.Delete(found, modes.Quiet, modes.Ignores))
             from added in IO.lift(() => Conversions.Present(doc.Objects.Add(geometry, attributes)).ToFin(Fault.Of(RhinoReason.Declined, found.Id)))
             select added).Bracket());

    private static EditStage<T> Staging<T>(RhinoDoc doc) where T : GeometryBase {
        EditStage<T> stage = EditStage.Geometry<T>();
        return stage with {
            Copy = live => Scopes.Transfer(stage.Copy(live), staged => Parented(doc, live, staged)),
            Unchanged = ComponentContent.Same,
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

    // --- [BACKGROUND]

    public static IO<Seq<(Guid Id, Fin<Unit> Outcome)>> EditInBackground<T>(
        RhinoDoc doc, string name, ObjectTarget target, Func<T, IO<T>> edit, Option<ObjectModes> modes = default, bool preserveGrips = false,
        Option<Redraw> redraw = default, Option<int> workers = default, Option<IProgress<double>> progress = default) where T : GeometryBase {
        ObjectModes mode = modes.IfNone(ObjectModes.Respected);
        EditStage<T> stage = Staging<T>(doc);
        return (from rows in target.In(doc).Map(found => found.Map(static (item, index) => (Object: item, Index: index))
                    .Filter(row => mode.Admits(doc, row.Object)).Map(static row => (Owner: ObjectRevision.Of(row.Object), row.Index)).Strict())
                from finished in atomIO(0)
                let turn = new AsyncSemaphore(1)
                from staged in rows.MapM(workers.IfNone(Environment.ProcessorCount), row =>
                    from made in Scopes.Acquired(Scopes.Transfer(Copied(row.Owner, turn), Made)).Try().runFin.As()
                    from count in finished.SwapIO(static count => count + 1)
                    from told in IO.lift(() => progress.Iter(sink => sink.Report((double)count / rows.Count)))
                    select made)
                from continued in IO.lift(static env => {
                    env.Token.ThrowIfCancellationRequested();
                    return unit;
                })
                let placed = rows.Map((row, at) => (Row: row, Made: staged[at])).MapM(entry => Placed(entry.Row.Owner, entry.Row.Index, entry.Made))
                from outcomes in staged.Exists(static made => made.IsSucc) ? Commits.Commit(doc, name, placed, redraw) : placed
                select outcomes).Bracket();

        IO<T> Copied(ObjectRevision owner, AsyncSemaphore turn)
            => IO.env.Bind(parent => use(IO.liftAsync(env => turn.EnterAsync(env.Token))).Bind(_ =>
                IO.lift(() => Current(doc, owner).Bind(found => Conversions.Cast<T>(found.Geometry, owner.Id))).Bind(stage.Copy).OnMainThread.Scoped(Some(parent))).Bracket());

        IO<T> Made(T copy)
            => IO.liftAsync(env => Task.Run(() => edit(copy).Bind(made => ReferenceEquals(copy, made)
                ? stage.Commit(copy, copy)
                : Scopes.Transfer(IO.pure(made), owned => stage.Commit(copy, owned)).Bind(owned => IO.lift(() => {
                    copy.Dispose();
                    return owned;
                }))).RunAsync(env).AsTask(), env.Token));

        IO<(Guid Id, Fin<Unit> Outcome)> Placed(ObjectRevision owner, int index, Fin<T> staged)
            => (from made in IO.lift(staged)
                from live in IO.lift(() => Current(doc, owner).Bind(found => Conversions.Cast<T>(found.Geometry, owner.Id)))
                from written in unless(stage.Unchanged(live, made), Replace(doc, owner.Id, made, mode, preserveGrips).Map(unit)).As()
                from dropped in IO.lift(made.Dispose)
                select written).Try().runFin.As().Map(outcome => (owner.Id, outcome.MapFail(error => Located(owner.Id, index, error))));
    }

    // --- [BATCH]

    public static IO<Seq<Guid>> Transform(RhinoDoc doc, ObjectTarget target, Transform transform, bool deleteOriginal = true, Option<ObjectModes> modes = default)
        => IO.lift(() => Fault.Unless(transform.IsValid, RhinoReason.Invalid, transform))
            .Bind(_ => Each(doc, target, modes, (found, _) => Some(
                IO.lift(() => Conversions.Present(doc.Objects.Transform(found, transform, deleteOriginal))
                    .ToFin(Fault.Of(RhinoReason.Declined, found.Id))))))
            .OnMainThread;

    public static IO<Seq<Guid>> TransformWithHistory(RhinoDoc doc, ObjectTarget target, Transform transform, Option<ObjectModes> modes = default)
        => IO.lift(() => Fault.Unless(transform.IsValid, RhinoReason.Invalid, transform))
            .Bind(_ => Each(doc, target, modes, (found, _) => Some(
                IO.lift(() => Conversions.Present(doc.Objects.TransformWithHistory(found, transform))
                    .ToFin(Fault.Of(RhinoReason.Declined, found.Id))))))
            .OnMainThread;

    public static IO<Seq<Guid>> Duplicate(RhinoDoc doc, ObjectTarget target, Option<ObjectModes> modes = default)
        => Each(doc, target, modes, (found, _) => Some(
            IO.lift(() => Conversions.Present(doc.Objects.Duplicate(found)).ToFin(Fault.Of(RhinoReason.Declined, found.Id)))));

    public static IO<Seq<Guid>> SetMode(RhinoDoc doc, ObjectTarget target, ObjectMode mode, Option<ObjectModes> modes = default)
        => IO.lift(() => Fault.Unless(mode is ObjectMode.Normal or ObjectMode.Locked or ObjectMode.Hidden, RhinoReason.Unsupported, mode))
            .Bind(_ => {
                ObjectModes policy = modes.IfNone(ObjectModes.Respected);
                return target.In(doc).Bind(found => found.IsEmpty
                    ? IO.pure(Seq<Guid>())
                    : Commits.Write(doc,
                        EditTransaction.Keep(doc, found.Map(static item => item.Id)) >> IO.lift(() => Calls.Each(found, (item, index) => {
                            bool ok = mode switch {
                                ObjectMode.Normal => (!item.IsLocked || doc.Objects.Unlock(item, policy.Ignores)) && (!item.IsHidden || doc.Objects.Show(item, policy.Ignores)),
                                ObjectMode.Locked => item.IsLocked || doc.Objects.Lock(item, policy.Ignores),
                                ObjectMode.Hidden => item.IsHidden || doc.Objects.Hide(item, policy.Ignores),
                                ObjectMode.InstanceDefinitionObject => false,
                            };
                            return Fault.Unless(ok, RhinoReason.Declined, item.Id, index).Map(_ => item.Id);
                        }))));
            }).OnMainThread;

    public static IO<Seq<Guid>> SetMaterial(RhinoDoc doc, ObjectTarget target, Option<Guid> renderMaterialId, Option<ObjectModes> modes = default)
        => IO.lift(() => renderMaterialId.Traverse(id => Conversions.Required(doc.RenderMaterials.Find(id), subject: id)).As())
            .Bind(resolved => {
                RenderMaterial? material = resolved.ValueUnsafe();
                return Each(doc, target, modes, (found, _) => Some(
                    Calls.Accepted(() => doc.Objects.ModifyRenderMaterial(found, material)).Map(_ => found.Id)));
            }).OnMainThread;

    public static IO<Seq<Guid>> SetMaterial(RhinoDoc doc, Seq<(Guid ObjectId, ComponentIndex Component)> parts, Option<Guid> renderMaterialId)
        => (from resolved in IO.lift(() => renderMaterialId.Traverse(id => Conversions.Required(doc.RenderMaterials.Find(id), subject: id)).As())
            let material = resolved.ValueUnsafe()
            from updated in parts.IsEmpty
                ? IO.pure(Seq<Guid>())
                : Commits.Write(doc,
                    EditTransaction.Keep(doc, parts.Map(static part => part.ObjectId)) >> IO.lift(() => Calls.Each(parts, (part, index) => {
                        using ObjRef reference = new(doc, part.ObjectId, part.Component);
                        return Fault.Unless(doc.Objects.ModifyRenderMaterial(reference, material), RhinoReason.Declined, (part.ObjectId, part.Component), index)
                            .Map(_ => part.ObjectId);
                    })))
            select updated).OnMainThread;

    public static IO<Seq<Guid>> DestroyMeshes(RhinoDoc doc, ObjectTarget target, MeshType meshType)
        => IO.lift(() => Conversions.Known(meshType))
            .Bind(valid => target.In(doc).Map(found => found.Map(item => {
                item.DestroyMeshes(valid);
                return item.Id;
            }).Strict())).OnMainThread;

    // --- [ANALYSIS]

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
