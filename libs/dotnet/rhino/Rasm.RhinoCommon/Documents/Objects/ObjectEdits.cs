using System.Runtime.CompilerServices;
using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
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
    private static Fin<RhinoObject> Current(RhinoDoc doc, ObjectRevision held)
        => from live in Conversions.Required(doc.Objects.FindId(held.Id), subject: held.Id)
           from same in Fault.Unless(live.RuntimeSerialNumber == held.RuntimeSerialNumber, RhinoReason.Mismatched, held.Id)
           select live;

    private static Error Located(Guid id, int index, Error error)
        => Error.Many(error.FoldM(leaf => Seq(leaf is { IsExceptional: true } or { IsCancellation: true }
            ? leaf
            : new Fault<RhinoReason>(id, leaf is Fault<RhinoReason> fault ? fault.Reason : None, index, leaf))).As());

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
        return prune == Prune.Delete
            ? Commits.Write(doc, target.Each(doc, found => doc.Objects.Delete(found, mode.Quiet, mode.Ignores)))
            : target.In(doc).Bind(found => IO.lift(() => {
                Seq<(Guid Id, Fin<Unit> Outcome)> outcomes = found.Map(static item => (Item: item, item.Id)).Strict().Map((row, index) => (
                    row.Id, Fault.Unless(!row.Item.IsReference && mode.Admits(doc, row.Item) && doc.Objects.Purge(row.Item), RhinoReason.Declined, row.Id, index))).Strict();
                return outcomes.Traverse(static row => row.Outcome.Map(_ => row.Id)).As()
                    .MapFail(error => outcomes.Exists(static row => row.Outcome.IsSucc) ? Fault.Of(RhinoReason.Unfinished, outcomes, inner: error) : error);
            })).OnMainThread;
    }

    // --- [EDITS]

    public static IO<Seq<Guid>> Edit<T>(
        RhinoDoc doc, ObjectTarget target, Func<RhinoObject, Seq<Step<T>>> steps, Option<ObjectModes> modes = default, bool preserveGrips = false) where T : GeometryBase
        => Each(doc, target, found => steps(found) switch {
            { IsEmpty: true } => None,
            var edits => Some(
                from live in IO.lift(() => Conversions.Cast<T>(found.Geometry, found.Id))
                from made in Scopes.Retained(live, Staging<T>(doc).Apply(live, edits))
                from written in ReferenceEquals(live, made) ? IO.pure(found.Id) : Rewritten(doc, found, made, modes.IfNone(ObjectModes.Respected), preserveGrips)
                select written),
        }, modes);

    public static IO<Seq<(Guid Id, TResult Result)>> Edit<T, TResult>(
        RhinoDoc doc, ObjectTarget target, Func<RhinoObject, T, IO<(T Geometry, TResult Result)>> edit, Option<ObjectModes> modes = default, bool preserveGrips = false) where T : GeometryBase
        => Each(doc, target, found => Some(
            from live in IO.lift(() => Conversions.Cast<T>(found.Geometry, found.Id))
            from edited in Scopes.Acquired(edit(found, live), result => ReferenceEquals(live, result.Geometry)
                ? unitIO
                : IO.lift(() => Calls.Disposed(Seq(result.Geometry))))
            let owned = edited.Geometry
            let stage = Staging<T>(doc)
            from written in stage.Unchanged(live, owned)
                ? IO.pure(found.Id)
                : Parented(doc, live, owned).Bind(staged => stage.Commit(live, staged)).Bind(made => Rewritten(doc, found, made, modes.IfNone(ObjectModes.Respected), preserveGrips))
            select (Id: written, edited.Result)), modes);

    public static IO<Seq<Guid>> Attributes(
        RhinoDoc doc, ObjectTarget target, Func<RhinoObject, Seq<Step<ObjectAttributes>>> steps, Option<ObjectModes> modes = default)
        => Each(doc, target, found => steps(found) switch {
            { IsEmpty: true } => None,
            var edits => Some(new EditStage<ObjectAttributes>(
                    Copy: static held => IO.lift(() => Conversions.Required(held.Duplicate(), subject: held.ObjectId)),
                    Unchanged: ComponentContent.Same,
                    Commit: (held, staged) => Calls.Accepted(() => doc.Objects.ModifyAttributes(found, staged, modes.IfNone(ObjectModes.Respected).Quiet)).Map(_ => held))
                .Apply(found.Attributes, edits)
                .Map(_ => found.Id)),
        }, modes);

    private static IO<Guid> Rewritten(RhinoDoc doc, RhinoObject found, GeometryBase made, ObjectModes modes, bool preserveGrips)
        => IO.lift(() => Current(doc, ObjectRevision.Of(found))).Bind(_ => Replace(doc, found.Id, made, modes, preserveGrips));

    public static IO<Seq<T>> Each<T>(
        RhinoDoc doc, ObjectTarget target, Func<RhinoObject, Option<IO<T>>> edit, Option<ObjectModes> modes = default, [CallerMemberName] string operation = "") {
        ObjectModes mode = modes.IfNone(ObjectModes.Respected);
        return target.In(doc)
            .Map(found => found.Map(static (item, index) => (Object: item, Index: index))
                .Filter(row => mode.Admits(doc, row.Object))
                .Choose(row => edit(row.Object).Map(run => (row.Object.Id, row.Index, Run: run))).Strict())
            .Bind(rows => rows.IsEmpty ? IO.pure(Seq<T>()) : Commits.Write(doc,
                EditTransaction.Keep(doc, rows.Map(static row => row.Id)) >> rows.MapM(static row => row.Run.Bracket().MapFail(error => Located(row.Id, row.Index, error))),
                operation: operation))
            .OnMainThread;
    }

    public static IO<Guid> Replace(RhinoDoc doc, Guid id, GeometryBase geometry, ObjectModes modes, bool preserveGrips = false)
        => (from found in IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id))
            from editable in IO.lift(() => Fault.Unless(!found.IsReference && modes.Admits(doc, found), RhinoReason.Declined, id))
            let swapped = Calls.Accepted(() => Swapped(doc, id, geometry, modes.Ignores)).Map(_ => id)
            let native = IO.lift(() => SetGeometry(doc, id, id, geometry, preserveGrips: preserveGrips, ignoresModes: modes.Ignores))
            from written in geometry switch {
                Light light => IO.lift(() => Conversions.Cast<LightObject>(found, id)).Bind(row => Lights.Modified(doc, row, light)).Map(_ => id),
                _ when Native.Available && found.ObjectType is ObjectType.MorphControl or ObjectType.Cage => native,
                _ => (Native.Available && geometry is not DetailView && (preserveGrips || modes.Ignores)
                        ? native | @catch(static error => error.Only(RhinoReason.Declined), _ => swapped)
                        : swapped)
                    | @catch(static error => error.Only(RhinoReason.Declined), _ => Readded(doc, found, geometry, modes)),
            }
            select written).OnMainThread;

    internal static Fin<Guid> SetGeometry(RhinoDoc doc, object subject, Guid id, GeometryBase geometry, Option<ObjectAttributes> attributes = default,
        bool preserveGrips = false, bool ignoresModes = false)
        => Native.Value<Guid>(subject, held => NativeMethods.rhino_object_geometry_set(Native.Address(doc, id), (ON_Geometry*)Interop.NativeGeometryConstPointer(geometry),
            (ON_3dmObjectAttributes*)attributes.Map(Native.ConstPointer).IfNone(nint.Zero), ignoresModes, preserveGrips, held), geometry, attributes);

    internal static bool Swapped(RhinoDoc doc, Guid id, GeometryBase geometry, bool ignoreModes) {
        return geometry switch {
            Light light => doc.Lights.Modify(id, light),
            DetailView frame => doc.Objects.FindId(id) is DetailViewObject live && Framed(live, frame),
            _ => Replaced(),
        };

        bool Replaced() {
            using ObjRef target = new(doc, id);
            return doc.Objects.Replace(target, geometry, ignoreModes) || geometry switch {
                Brep brep => doc.Objects.Replace(target, brep),
                Extrusion extrusion => doc.Objects.Replace(target, extrusion),
                Surface surface => doc.Objects.Replace(target, surface),
                SubD subd => doc.Objects.Replace(target, subd),
                Mesh mesh => doc.Objects.Replace(target, mesh),
                Curve curve => doc.Objects.Replace(target, curve),
                TextEntity text => doc.Objects.Replace(target, text),
                Leader leader => doc.Objects.Replace(target, leader),
                TextDot dot => doc.Objects.Replace(target, dot),
                Hatch hatch => doc.Objects.Replace(target, hatch),
                Point point => doc.Objects.Replace(target, point),
                PointCloud cloud => doc.Objects.Replace(target, cloud),
                _ => false,
            };
        }

        static bool Framed(DetailViewObject live, DetailView frame) {
            live.m_edited_geometry = frame;
            return live.CommitChanges();
        }
    }

    internal static bool Swapped(RhinoDoc doc, Guid id, RhinoObject made) {
        using ObjRef target = new(doc, id);
        return doc.Objects.Replace(target, made);
    }

    private static IO<Guid> Readded(RhinoDoc doc, RhinoObject found, GeometryBase geometry, ObjectModes modes)
        => Commits.Write(doc,
            (from attributes in Scopes.Acquired(Calls.Of(found.Attributes.Duplicate))
             from deleted in Calls.Accepted(() => doc.Objects.Delete(found, modes.Quiet, modes.Ignores))
             from added in IO.lift(() => Conversions.Present(doc.Objects.Add(geometry, attributes)).ToFin(Fault.Of(RhinoReason.Declined, found.Id)))
             select added).Bracket());

    public static IO<Seq<(Guid Id, Fin<Unit> Outcome)>> EditInBackground<T>(
        RhinoDoc doc, string name, ObjectTarget target, Func<T, IO<T>> edit, Option<ObjectModes> modes = default, bool preserveGrips = false,
        Option<Redraw> redraw = default, Option<int> workers = default, Option<IProgress<double>> progress = default) where T : GeometryBase {
        ObjectModes mode = modes.IfNone(ObjectModes.Respected);
        EditStage<T> stage = Staging<T>(doc);
        return (from rows in target.In(doc).Map(found => found.Map(static (item, index) => (Object: item, Index: index))
                    .Filter(row => mode.Admits(doc, row.Object)).Map(static row => (Owner: ObjectRevision.Of(row.Object), row.Index)).Strict()).OnMainThread
                from finished in atomIO(0)
                from turn in Scopes.Acquired(IO.lift(static () => new AsyncSemaphore(1)))
                from staged in rows.MapM(workers.IfNone(System.Environment.ProcessorCount), row =>
                    from made in Scopes.Acquired(Scopes.Transfer(Copied(row.Owner, turn), Made)).Try().runFin.As()
                    from count in finished.SwapIO(static count => count + 1)
                    from told in IO.lift(() => progress.Iter(sink => sink.Report((double)count / rows.Count)))
                    select made)
                from continued in IO.lift(static env => {
                    env.Token.ThrowIfCancellationRequested();
                    return unit;
                })
                let placed = rows.Zip(staged).MapM(entry => Placed(entry.First.Owner, entry.First.Index, entry.Second))
                from outcomes in staged.Exists(static made => made.IsSucc) ? Commits.Commit(doc, name, placed, redraw) : placed
                select outcomes).Bracket();

        IO<T> Copied(ObjectRevision owner, AsyncSemaphore turn)
            => IO.env.Bind(parent => use(IO.liftAsync(env => turn.EnterAsync(env.Token))).Bind(_ =>
                Live(owner).Bind(stage.Copy).OnMainThread.Scoped(Some(parent))).Bracket());

        IO<T> Live(ObjectRevision owner) => IO.lift(() => Current(doc, owner).Bind(found => Conversions.Cast<T>(found.Geometry, owner.Id)));

        IO<T> Made(T copy)
            => IO.liftAsync(env => Task.Run(() => edit(copy).Bind(made => Edited(copy, made)).RunAsync(env).AsTask(), env.Token));

        IO<T> Edited(T copy, T made)
            => ReferenceEquals(copy, made) ? stage.Commit(copy, copy) : Scopes.Transfer(IO.pure(made), owned => stage.Commit(copy, owned))
                .Bind(owned => IO.lift(copy.Dispose).Map(_ => owned));

        IO<(Guid Id, Fin<Unit> Outcome)> Placed(ObjectRevision owner, int index, Fin<T> staged)
            => (from made in IO.lift(staged)
                from live in Live(owner)
                from written in unless(stage.Unchanged(live, made), Replace(doc, owner.Id, made, mode, preserveGrips).Map(unit)).As()
                select written).Try().runFin.As().Map(outcome => (owner.Id, outcome.MapFail(error => Located(owner.Id, index, error))));
    }

    public static IO<Seq<Guid>> Transform(RhinoDoc doc, ObjectTarget target, Transform transform, bool deleteOriginal = true, Option<ObjectModes> modes = default) {
        return IO.lift(() => Fault.Unless(transform.IsValid, RhinoReason.Invalid, transform))
            .Bind(_ => Each(doc, target, found => Some(deleteOriginal && !ObjectModes.Respected.Admits(doc, found)
                ? Protected(new ObjectTarget.Ids([found.Id])).Map(_ => found.Id)
                : IO.lift(() => Conversions.Present(doc.Objects.Transform(found, transform, deleteOriginal))
                    .ToFin(Fault.Of(RhinoReason.Declined, found.Id)))), modes))
            .OnMainThread;

        IO<Seq<Guid>> Protected(ObjectTarget held)
            => Edit<GeometryBase>(doc, held, _ => [Step.Transformed<GeometryBase>(transform)], modes)
                >> Attributes(doc, held, _ => [Step.Of<ObjectAttributes>(style => transform.IsIdentity || style.Transform(transform))], modes);
    }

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

    private static IO<Seq<GeometryPair>> Section(RhinoObject source, Plane plane, string name, Option<double> thickness, double tolerance) {
        return Scopes.Captured(() => thickness.Match(
                Some: width => (Geometry: source.CreateSlices(plane, name, width, tolerance, out ObjectAttributes[] rows), Attributes: rows),
                None: () => (Geometry: source.CreateSections(plane, name, tolerance, out ObjectAttributes[] rows), Attributes: rows)),
                static made => [.. made.Geometry ?? [], .. made.Attributes ?? []])
            .Bind(made => IO.lift(Paired(made.Geometry, made.Attributes)));

        Fin<Seq<GeometryPair>> Paired(GeometryBase[]? geometry, ObjectAttributes[]? attributes)
            => geometry is null || geometry.Length != (attributes?.Length ?? 0)
                ? Fault.Of(RhinoReason.Mismatched, (source.Id, geometry?.Length, attributes?.Length))
                : Calls.Each(toSeq(geometry), (shape, index) =>
                    from held in Calls.Validated<GeometryBase>(shape, source.Id, index)
                    from style in Calls.Validated<ObjectAttributes>(attributes?[index], source.Id, index)
                    select new GeometryPair(held, Some(style)));
    }

    // --- [FACTS]

    extension(RhinoObject o) {
        public Option<GumballFrame> AlignedGumballFrame => Conversions.Present(o.TryGetGumballFrameForCurrentAlignment(out GumballFrame frame), frame);

        public Option<bool> Closed
            => (o.ShortDescriptionWithClosedStatus(prepend: false, plural: false, out int status), status) switch {
                (_, 1) => false,
                (_, 2) => true,
                _ => None,
            };
    }
}
