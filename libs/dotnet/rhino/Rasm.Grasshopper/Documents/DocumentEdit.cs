using System.Runtime.CompilerServices;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Extensions;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Diagnostics;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Grasshopper2.SpecialObjects;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Skinning;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Files;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using static Rasm.Traversals.Effects;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ObjectSource {
    public sealed record Instance(IDocumentObject Object) : ObjectSource;

    public sealed record Type(Guid IoId) : ObjectSource {
        public Option<string> Init { get; init; }
    }

    public sealed record Value(object Data) : ObjectSource;

    public sealed record Stored(Snippet Snippet) : ObjectSource;
}

public closed record DropPoint {
    public sealed record Given(PointF Point) : DropPoint;

    public sealed record Cursor : DropPoint;

    public static implicit operator DropPoint(PointF point) => new Given(point);

    internal IO<PointF> On(Document document)
        => this switch {
            Given { Point: var point } => IO.lift(() => Fault.Unless(float.IsFinite(point.X) && float.IsFinite(point.Y),
                RhinoReason.Invalid, point).Map(_ => point)),
            Cursor => IO.lift(() => Optional(Editor.Instance?.Canvas)
                .Filter(canvas => ReferenceEquals(canvas.Document, document))
                .ToFin(Fault.Of(RhinoReason.Unavailable, (nameof(Cursor), document.Identity)))
                .Map(static canvas => canvas.Map(Mouse.Position, Grasshopper2.UI.Flex.CoordinateSystem.Screen, Grasshopper2.UI.Flex.CoordinateSystem.Content)))
                .OnMainThread,
        };
}

public sealed record Applied(Seq<IDocumentObject> Placed, Option<Node> Node) {
    public int ActionCount { get; internal init; }
    public Seq<HashMap<Guid, Guid>> Merges { get; internal init; }
    internal IO<bool> Rewind { get; init; } = IO.pure(value: false);
    public IO<bool> Withdraw { get; internal init; } = IO.pure(value: false);
    public Option<Error> AutoSaveFailure { get; internal init; }
    public Option<Error> NotificationFailure { get; internal init; }
}

public readonly record struct DocumentRevision(Guid Identity, Guid Hash) {
    public static IO<DocumentRevision> Read(Document document)
        => IO.lift(() => Fault.Unless(document.State is not (DocumentState.Closing or DocumentState.Closed),
            RhinoReason.Unavailable, document.Identity).Map(_ => Current(document))).OnMainThread;

    internal static DocumentRevision Current(Document document) => new(document.Identity, document.Hash);
}

public closed record DocumentEdit {
    public sealed record Place(ObjectSource Source, DropPoint At) : DocumentEdit;

    public sealed record Merge(GrasshopperSource Source, DropPoint At) : DocumentEdit {
        public PasteBehaviour Connections { get; init; }
    }

    public sealed record Change(ObjectQuery Objects, ObjectChange To) : DocumentEdit;

    public sealed record Wire(WireEdit Edit) : DocumentEdit;

    public sealed record Sides(Component Component, SideEdit Edit) : DocumentEdit;

    public sealed record Assign(IParameter Parameter, ITree Data) : DocumentEdit {
        public Guid Gesture { get; init; } = Guid.NewGuid();
        public Option<ITree> Expected { get; init; }

        public static Fin<Seq<DocumentEdit>> Updated<T>(IParameter<T> parameter, Func<Tree<T>, Fin<Tree<T>>> change, Guid gesture = default) where T : notnull
            => from writable in Fault.Unless(!parameter.IsDriven(), RhinoReason.Unwritable, parameter.InstanceId)
               let before = parameter.PersistentData
               from after in change(before)
               select ReferenceEquals(before, after) ? Seq<DocumentEdit>() :
                   Seq<DocumentEdit>(new Assign(parameter, after) { Expected = Some<ITree>(before), Gesture = gesture });

        internal Fin<Unit> Apply(Document document, ActionList actions)
            => Member(document, Parameter).Bind(_ => Fault.Unless(Expected.ForAll(before => ReferenceEquals(before, Parameter.PersistentDataWeak)
                && !Parameter.IsDriven()), RhinoReason.Declined, Parameter.InstanceId)).Map(_ => {
                    actions.Add(new PersistentDataAction(Parameter, Gesture));
                    Parameter.PersistentDataWeak = Data;
                    return Parameter.ParentObject is IDeclaredHost host ? host.Host.Assigned(actions) : unit;
                });
    }

    public sealed record Arrange(ObjectQuery Objects, params Seq<ObjectPlacement> Placements) : DocumentEdit;

    public sealed record Effect(Func<Document, Fin<(Grasshopper2.Undo.Action Undo, IO<Unit> Commit)>> Prepare) : DocumentEdit;

    private static readonly ConditionalWeakTable<Document, SemaphoreSlim> s_editing = [];

    private static readonly Seq<(Effects Object, Effects Record, Action<IDocumentObject> Expire, Action<Document> Respond)> s_responses = [
        (Effects.ExpireLayout, Effects.ExpireLayout | Effects.InvalidateLayout, static target => {
            target.OnLayoutChanged();
            target.Attributes?.InvalidateLayout();
        }, static document => Optional(Editor.Instance?.Canvas).Filter(canvas => ReferenceEquals(canvas.Document, document)).Iter(static canvas => canvas.Invalidate())),
        (Effects.ExpireSolution, Effects.ExpireSolution | Effects.InvalidateSolution, static target => target.Expire(), DocumentSolutions.Schedule),
        (Effects.ExpireDisplay, Effects.ExpireDisplay | Effects.InvalidateDisplay, static target => target.OnDisplayChanged(), static document => document.Display.UpdateDisplay()),
    ];

    // --- [TRANSACTIONS]

    public static IO<Applied> Apply(Document document, VerbNoun name, params Seq<DocumentEdit> edits)
        => Apply(document, name, () => edits);

    public static IO<Applied> Apply(Document document, DocumentRevision expected, VerbNoun name, params Seq<DocumentEdit> edits)
        => Apply(document, name, () => Fault.Unless(DocumentRevision.Current(document) == expected, RhinoReason.Mismatched, (document.Identity, expected)).Map(_ => edits));

    public static IO<Applied> Apply(Document document, VerbNoun name, Func<Fin<Seq<DocumentEdit>>> plan)
        => Apply(document, name, IO.lift(plan));

    public static IO<Applied> Apply(Document document, VerbNoun name, IO<Seq<DocumentEdit>> plan)
        => Exclusive(document, plan.OnMainThread.Bind(edits => IO.env.Bind(environment => Attempted(document, name, edits, environment).Uninterrupted)));

    internal static IO<Option<Applied>> Preview(Document document, VerbNoun name, Option<Applied> prior, Seq<DocumentEdit> edits) {
        History history = document.Undo;
        IO<Unit> Suspend(Applied held)
            => Scopes.Acquired(held.Rewind.Bind(undone => IO.lift(Fault.Unless(undone, RhinoReason.Mismatched, document.Identity))),
                _ => IO.lift(() => Fault.Unless(held.Node.Exists(node => node == history.FirstRedo), RhinoReason.Mismatched, document.Identity)
                    .Map(_ => fun(history.Redo)())).OnMainThread);

        return Exclusive(document, IO.env.Bind(environment => prior.Traverse(Suspend).As()
            .Bind(_ => Attempted(document, name, edits, environment)).BracketFail().Map(changed => {
                _ = prior.Bind(static held => held.Node).Iter(history.Remove);
                return Some(changed).Filter(static held => held.Node.IsSome);
            }).OnMainThread.Uninterrupted));
    }

    internal static IO<T> Exclusive<T>(Document document, IO<T> body)
        => (from entered in Scopes.Acquired(IO.lift(() => {
            SemaphoreSlim gate = s_editing.GetValue(document, static _ => new SemaphoreSlim(1));
            return Fault.Unless(gate.Wait(0, CancellationToken.None), RhinoReason.Taken, document.Identity).Map(_ => gate);
        }), static gate => IO.lift(() => ignore(gate.Release())))
            from ready in IO.lift(() => Fault.Unless(document.State is not (DocumentState.Closing or DocumentState.Closed),
                RhinoReason.Unavailable, document.Identity)).OnMainThread
            from result in body
            select result).Bracket();

    private static IO<Applied> Attempted(Document document, VerbNoun name, Seq<DocumentEdit> edits, EnvIO environment) {
        Fin<Applied> Recorded(ActionList actions, Seq<HashMap<Guid, Guid>> merges)
            => from active in environment.Token.IsCancellationRequested ? Fin.Fail<Unit>(Errors.Cancelled) : unit
               from record in Try.lift(() => Optional(actions.ToRecord(name))).Run()
               from published in record.Match(
                   Some: entry => Publish(document, entry, actions),
                   None: static () => new Applied([], None))
               select published with { Merges = merges, ActionCount = actions.Count };

        IO<Unit> Reverted(ActionList actions)
            => IO.lift(() => toSeq(actions.Actions.Reverse()).Map(action => Try.lift(() =>
                    Fault.Unless(action.PrepareUndo(document) & action.PerformUndo(document), RhinoReason.Unfinished, action))
                    .Run()).Strict().Traverse(identity).As().Map(static _ => unit))
                .Ensuring(IO.lift(() => Respond(document, actions, modified: false)))
                .OnMainThread;

        return IO.lift(static () => ActionList.Empty).Transferring(actions =>
            edits.ChooseM(edit => IO.lift(() => edit.Perform(document, actions)).Flatten().OnMainThread).Scoped(Some(environment))
                .Bind(merges => IO.lift(() => Recorded(actions, merges)).OnMainThread), Reverted);
    }

    private static Fin<Applied> Publish(Document document, Record record, ActionList actions) {
        History history = document.Undo;
        Node? before = history.FirstUndo;
        Fin<Unit> added = Try.lift(() => {
            history.Do(record);
            return unit;
        }).Run();
        Node? node = history.FirstUndo;
        return added.IsFail && ReferenceEquals(before, node)
            ? added.Map(static _ => new Applied([], None))
            : FinalizeCommit(document, history, record, actions, added, node);
    }

    private static Applied FinalizeCommit(Document document, History history, Record record, ActionList actions, Fin<Unit> added, Node? node) {
        (AutoSaveReason reason, Seq<Guid> placed) = toSeq(actions.Actions).Fold(
            (Reason: AutoSaveReason.Unspecified, Placed: Seq<Guid>()),
            static (held, action) => (
                held.Reason | action switch {
                    CreateObjectAction => AutoSaveReason.ObjectAdded,
                    DeleteObjectAction => AutoSaveReason.ObjectRemoved,
                    ReplaceObjectAction => AutoSaveReason.ObjectAdded | AutoSaveReason.ObjectRemoved,
                    ConnectAction => AutoSaveReason.WireAdded,
                    DisconnectAction => AutoSaveReason.WireRemoved,
                    PinAttachAction or PinDetachAction => AutoSaveReason.PinChanged,
                    ObjectActivityAction { Activity: ObjectActivity.Enabled } => AutoSaveReason.ObjectDisabled,
                    ObjectActivityAction => AutoSaveReason.ObjectEnabled,
                    ParameterModifierAction => AutoSaveReason.ModifiersChanged,
                    ExpressionEnabledAction or ExpressionTextAction => AutoSaveReason.ExpressionChanged,
                    _ => AutoSaveReason.ObjectChanged,
                },
                action is CreateObjectAction created ? held.Placed.Add(created.InstanceId) : held.Placed));
        Option<Error> notifications = (added, Try.lift(() => Respond(document, actions, modified: true)).Run())
            .Apply(static (_, _) => unit).As().Match(Succ: static _ => Option<Error>.None, Fail: static error => Some(error));
        Option<Error> autoSaveFailure = document.State is DocumentState.Active or DocumentState.Inactive
            ? Try.lift(() => document.File.AutoSave(reason)).Run().Match(
                Succ: result => result is AutoSaveResult.Failure ? Some<Error>(Fault.Of(RhinoReason.Unwritable, (document.Identity, reason))) : None,
                Fail: static error => Some(error))
            : None;
        int change = document.Modifications;
        IO<bool> rewind = IO.lift(() => node is { } committed && history.FirstUndo == committed
            && ReferenceEquals(committed.Record, record) && document.Modifications == change && fun(history.Undo)().Return(anything: true)).OnMainThread;
        return new Applied(Conversions.Rows(placed.Distinct().Map(document.Objects.Find)), Optional(node)) {
            AutoSaveFailure = autoSaveFailure,
            NotificationFailure = notifications,
            Rewind = rewind,
            Withdraw = Exclusive(document, rewind.Map(undone => undone && node is { } held && fun(() => history.Remove(held))().Return(anything: true)).OnMainThread),
        };
    }

    private static Unit Respond(Document document, ActionList actions, bool modified) {
        (Effects response, HashMap<Guid, Effects> responses) = toSeq(actions.Actions).Fold((Combined: Effects.None, Members: HashMap<Guid, Effects>()),
            static (held, action) => (held.Combined | action.Response,
                action is ObjectAction target ? held.Members.AddOrUpdate(target.Id, held.Members.Find(target.Id).IfNone(Effects.None) | target.Response) : held.Members));
        Seq<(IDocumentObject Member, Effects Effects)> touched = toSeq(responses.AsIterable())
            .Choose(row => Optional(document.Objects.Find(row.Key)).Map(member => (member, row.Value))).Strict();
        _ = modified ? unit : touched.Choose(static row => Optional(row.Member.ParentObject as IDeclaredHost))
            .Distinct().Iter(static host => host.Host.Restored());
        return touched.Iter(static row => s_responses.Filter(response => row.Effects.HasFlag(response.Object)).Iter(response => response.Expire(row.Member)))
            .Return(modified ? touched.Filter(static row => (row.Effects & ~Effects.ExpireLayout) is not Effects.None) : [])
            .Iter(static row => row.Member.SetModificationInfo())
            .Return(s_responses.Filter(row => (response & row.Record) is not Effects.None))
            .Iter(row => row.Respond(document));
    }

    // --- [EDITS]

    private IO<Option<HashMap<Guid, Guid>>> Perform(Document document, ActionList actions) {
        IO<Option<HashMap<Guid, Guid>>> Merged(GrasshopperSource source, PointF point, PasteBehaviour connections = default)
            => MergeFrom(document, source, point, connections, actions).Map(static mapping => Some(mapping));

        static IO<Option<HashMap<Guid, Guid>>> Changed(IO<Unit> edit) => edit.Map(static _ => Option<HashMap<Guid, Guid>>.None);

        return this switch {
            Place place => place.At.On(document).Bind(point => place.Source switch {
                ObjectSource.Instance instance => Changed(IO.lift(() => PlaceObject(document, instance.Object, point, actions))),
                ObjectSource.Type type => Changed(IO.lift(() => Optional(ObjectProxies.FindById(type.IoId)?.Emit(type.Init.ValueUnsafe()))
                    .ToFin(Fault.Of(RhinoReason.Declined, type.IoId))
                    .Bind(target => PlaceObject(document, target, point, actions)))),
                ObjectSource.Value { Data: var data } => Changed(IO.lift(() => Optional(ObjectProxies.TryEmit<IParameter>(ObjectProxies.StandardParameterIoId(data.GetType())))
                    .ToFin(Fault.Of(RhinoReason.Mismatched, data.GetType())).Bind(parameter => {
                        parameter.PersistentDataWeak = Garden.ITreeFromIPears([Garden.IPear(data)]);
                        return PlaceObject(document, parameter, point, actions);
                    }))),
                ObjectSource.Stored stored => IO.lift(() => FilePath.From(stored.Snippet.File)).Bind(path => Merged(new GrasshopperSource.OnDisk(path), point)),
            }),
            Merge merge => merge.At.On(document).Bind(point => Merged(merge.Source, point, merge.Connections)),
            Change change => Changed(IO.lift(() => change.To.Apply(document, change.Objects.Find(document), actions))),
            Wire wire => Changed(IO.lift(() => wire.Edit.Apply(document, actions))),
            Sides sides => Changed(IO.lift(() => Member(document, sides.Component).Bind(_ => sides.Edit.Apply(sides.Component, actions)))),
            Assign assign => Changed(IO.lift(() => assign.Apply(document, actions))),
            Arrange arrange => Changed(IO.lift(() => ObjectPlacement.Arranged(document, arrange.Objects.Find(document), arrange.Placements, SnappingSettings.Current)
                .Iter(move => {
                    actions.Add(new PivotAction(move.Object));
                    move.Object.Attributes.Pivot = move.Pivot;
                }))),
            Effect effect => Changed(IO.lift(() => effect.Prepare(document)).Bind(change => {
                actions.Add(change.Undo);
                return change.Commit;
            })),
        };
    }

    private static IO<HashMap<Guid, Guid>> MergeFrom(Document document, GrasshopperSource content, PointF point, PasteBehaviour connections, ActionList actions)
        => content.Open(new Opening()).Bind(merged => IO.lift(() => {
            ObjectList source = merged.Objects;
            int count = source.Count;
            HashMap<Guid, Guid> mapping = toHashMap(source.ChangeAllIds().Select(static pair => (pair.Key, pair.Value)));
            toSeq(source.Forwards).Iter(static member => {
                member.SetCreationInfo();
                member.Attributes.Layout(Shape.Default);
            });
            PointF offset = point - source.AttributeBounds.Center;
            toSeq(source.Attributes).Iter(attributes => attributes.Move(offset.X, offset.Y));
            return Fault.Unless(count > 0 && document.Objects.Absorb(source, connections.HasFlag(PasteBehaviour.ReinstateInputs),
                connections.HasFlag(PasteBehaviour.ReinstateOutputs), actions) == count, RhinoReason.Declined, content).Map(_ => mapping);
        }).OnMainThread).Bracket();

    internal static Fin<Unit> Member(Document document, IDocumentObject member)
        => Fault.Unless(member.Document == document && (ReferenceEquals(document.Objects.Find(member.InstanceId), member)
                || (member is IPin pin && document.Objects.Pins.Any(held => ReferenceEquals(held, pin)))),
            RhinoReason.Invalid, (document.Identity, member.InstanceId, member.Document?.Identity));

    internal static IO<T> Added<T>(Document document, T target) where T : IDocumentObject
        => IO.lift(() => Fault.Unless(document.Objects.Add(target), RhinoReason.Declined, target.Nomen.Name).Map(_ => target))
            | @catch(static error => error.HasException<LoggedException>(), error => IO.fail<T>(Fault.Of(RhinoReason.Declined, target.Nomen.Name, inner: error)));

    internal static Fin<Unit> PlaceObject(Document document, IDocumentObject member, PointF at, ActionList actions) {
        Fin<Unit> PlaceAt(IDocumentObject target, PointF point) {
            CreateObjectAction undo = new(GrasshopperIO.IO.GetIoId(target.GetType()), target.InstanceId, point);
            Fin<bool> added = Try.lift(() => document.Objects.Add(target, point)).Run();
            _ = Optional(document.Objects.Find(target.InstanceId)).Filter(item => ReferenceEquals(item, target)).Iter(_ => actions.Add(undo));
            return added.Bind(success => Fault.Unless(success, RhinoReason.Declined, target.Nomen.Name)).Map(_ => {
                target.SetCreationInfo();
                return unit;
            });
        }

        Fin<Unit> Paired(JumpObject jump) {
            jump.Attributes.Layout(Shape.Default);
            float offset = (jump.Attributes.Bounds.Width + SnappingSettings.Current.HorizontalGapSize) / 2f;
            JumpObject twin = new() { Colour = jump.Colour, Family = Guid.NewGuid(), Order = 1 };
            (jump.Family, jump.Order) = (twin.Family, 0);
            return PlaceAt(jump, at.Move(-offset, 0f)).Bind(_ => PlaceAt(twin, at.Move(offset, 0f)));
        }

        return Try.lift(() => member switch {
            _ when !float.IsFinite(at.X) || !float.IsFinite(at.Y) => Fault.Of(RhinoReason.Invalid, at),
            _ when member.Document is not null || member.ParentObject is not null => Fault.Of(RhinoReason.Declined, member.InstanceId),
            _ when member.EntireFamily.Any(item => document.Objects.Contains(item.InstanceId, ObjectLevel.Both))
                => Fault.Of(RhinoReason.Repeated, member.InstanceId),
            JumpObject jump when jump.Family == Guid.Empty => Paired(jump),
            _ => PlaceAt(member, at),
        }).Run().MapFail(error => error.HasException<LoggedException>() ? Fault.Of(RhinoReason.Declined, member.Nomen.Name, inner: error) : error);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentHistory {
    public static HostEvent<Unit> Changed(History history)
        => HostEvent.Of<UndoEventArgs>(handler => history.Modified += handler, handler => history.Modified -= handler).Signal()
            + HostEvent.Of<UndoEventArgs>(handler => history.Undone += handler, handler => history.Undone -= handler).Signal()
            + HostEvent.Of<UndoEventArgs>(handler => history.Redone += handler, handler => history.Redone -= handler).Signal();

    public static IO<Seq<(Node Node, Grasshopper2.Undo.Action Action)>> Actions(History history)
        => IO.lift(() => (toSeq(history.CentralUndoSequence) + toSeq(history.CentralRedoSequence))
            .Bind(static node => LanguageExt.Seq.repeat(node, node.Record.Count))
            .Zip(toSeq(history.UndoActions) + toSeq(history.RedoActions), static (node, action) => (Node: node, Action: action))
            .Strict()).OnMainThread;

    public static IO<bool> Undo(History history)
        => DocumentEdit.Exclusive(history.Document, IO.lift(() => history.FirstUndo is not null && fun(history.Undo)().Return(anything: true)).OnMainThread);

    public static IO<bool> Redo(History history)
        => DocumentEdit.Exclusive(history.Document, IO.lift(() => history.FirstRedo is not null && fun(history.Redo)().Return(anything: true)).OnMainThread);

    public static IO<Unit> Clear(History history)
        => DocumentEdit.Exclusive(history.Document, IO.lift(history.Clear).OnMainThread);

    public static IO<Unit> Restore(History history, Node node)
        => DocumentEdit.Exclusive(history.Document, IO.lift(() => Fault.Unless(node == history.Root || history.Root.IsDescendantNode(node),
            RhinoReason.Missing, node).Map(_ => {
                Action<Node> move = node.IsRoot || node.Record.State is Grasshopper2.Undo.State.Undo ? history.Undo : history.Redo;
                move(node);
                return unit;
            })).OnMainThread);

    public static IO<Unit> Withdraw(History history, Node node)
        => DocumentEdit.Exclusive(history.Document,
            IO.lift(() => history.Root.IsDescendantNode(node)).Bind(held => when(held, IO.lift(() => history.Remove(node))).As()).OnMainThread);
}
