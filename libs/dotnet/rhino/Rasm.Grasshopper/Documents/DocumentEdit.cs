using System.Runtime.CompilerServices;
using Eto.Drawing;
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
using Rasm.Storage.Files;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Components;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using static Rasm.Traversals.Effects;

namespace Rasm.Grasshopper.Documents;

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
                .Map(static canvas => canvas.Map(Eto.Forms.Mouse.Position, Grasshopper2.UI.Flex.CoordinateSystem.Screen, Grasshopper2.UI.Flex.CoordinateSystem.Content)))
                .OnMainThread,
        };
}

public sealed record Applied(Seq<IDocumentObject> Placed, Option<Node> Node) {
    public Seq<HashMap<Guid, Guid>> Merges { get; internal init; }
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

        internal Fin<Unit> Apply(Document document, ActionList actions)
            => Member(document, Parameter).Map(_ => {
                actions.Add(new PersistentDataAction(Parameter, Gesture));
                Parameter.PersistentDataWeak = Data;
                return Parameter.ParentObject is IDeclaredHost host ? host.Host.Assigned(actions) : unit;
            });
    }

    public sealed record Arrange(ObjectQuery Objects, params Seq<ObjectPlacement> Placements) : DocumentEdit;

    public sealed record Effect(Func<ActionList, IO<Unit>> Run) : DocumentEdit;

    private static readonly ConditionalWeakTable<Document, SemaphoreSlim> s_editing = [];

    public static IO<Applied> Apply(Document document, VerbNoun name, params Seq<DocumentEdit> edits)
        => Apply(document, name, None, edits);

    public static IO<Applied> Apply(Document document, DocumentRevision expected, VerbNoun name, params Seq<DocumentEdit> edits)
        => Apply(document, name, Some(expected), edits);

    private static IO<Applied> Apply(Document document, VerbNoun name, Option<DocumentRevision> expected, Seq<DocumentEdit> edits)
        => Exclusive(document,
            from current in IO.lift(() => Fault.Unless(expected.ForAll(revision => DocumentRevision.Current(document) == revision),
                RhinoReason.Mismatched, (document.Identity, expected))).OnMainThread
            from result in IO.env.Bind(environment => Attempted(document, name, edits, environment).Uninterrupted)
            select result);

    internal static IO<T> Exclusive<T>(Document document, IO<T> body)
        => (from entered in Scopes.Acquired(IO.lift(() => {
            SemaphoreSlim gate = s_editing.GetValue(document, static _ => new SemaphoreSlim(1));
            return Fault.Unless(gate.Wait(0), RhinoReason.Taken, document.Identity).Map(_ => gate);
        }), static gate => IO.lift(() => ignore(gate.Release())))
            from ready in IO.lift(() => Fault.Unless(document.State is not (DocumentState.Closing or DocumentState.Closed),
                RhinoReason.Unavailable, document.Identity)).OnMainThread
            from result in body
            select result).Bracket();

    private static IO<Applied> Attempted(Document document, VerbNoun name, Seq<DocumentEdit> edits, EnvIO environment)
        => from actions in IO.lift(static () => ActionList.Empty)
           from changed in edits.FoldM(Seq<HashMap<Guid, Guid>>(), (merges, edit) => IO.lift(() => edit.Perform(document, actions))
                   .Flatten().OnMainThread.Map(added => merges + added.ToSeq()))
               .Scoped(Some(environment)).Try().runFin.As()
           from committed in IO.lift(Fin<Applied> () =>
               from merges in changed
               from active in environment.Token.IsCancellationRequested ? Fin.Fail<Unit>(Errors.Cancelled) : Fin.Succ(unit)
               from record in Try.lift(() => Optional(actions.ToRecord(name))).Run()
               from published in record.Match(
                   Some: entry => Publish(document, entry, actions),
                   None: static () => Fin.Succ(new Applied([], None)))
               select published with { Merges = merges }).OnMainThread
           from applied in committed.Match(Succ: IO.pure, Fail: error => Rollback(document, actions)
               .MapFail(failed => Error.Many(error, failed)) >> IO.fail<Applied>(error))
           select applied;

    private static IO<Unit> Rollback(Document document, ActionList actions)
        => IO.lift(Fin<Unit> () => {
            Seq<Error> failures = toSeq(actions.Actions.Reverse()).Choose(action => Try.lift<Unit>(() =>
                Fault.Unless(action.PrepareUndo(document) && action.PerformUndo(document), RhinoReason.Unfinished, action))
                .Run().Match(Succ: static _ => Option<Error>.None, Fail: static error => Some(error))).Strict();
            return failures.IsEmpty ? unit : Error.Many(failures);
        })
            .Ensuring(IO.lift(() => Respond(document, actions, modified: false)))
            .OnMainThread;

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
        return new Applied(Conversions.Rows(placed.Distinct().Map(document.Objects.Find)), Optional(node)) {
            AutoSaveFailure = autoSaveFailure,
            NotificationFailure = notifications,
            Withdraw = Exclusive(document, IO.lift(() => node is { } committed && history.FirstUndo == committed
                && ReferenceEquals(committed.Record, record) && document.Modifications == change
                && fun(() => {
                    history.Undo();
                    history.Remove(committed);
                })().Return(true)).OnMainThread),
        };
    }

    private static Unit Respond(Document document, ActionList actions, bool modified) {
        (Effects response, HashMap<Guid, Effects> responses) = toSeq(actions.Actions).Fold((Effects.None, HashMap<Guid, Effects>()),
            static (held, action) => (held.Item1 | action.Response,
                action is ObjectAction target ? held.Item2.AddOrUpdate(target.Id, held.Item2.Find(target.Id).IfNone(Effects.None) | target.Response) : held.Item2));
        Seq<(IDocumentObject Member, Effects Effects)> touched = toSeq(responses.AsIterable())
            .Choose(row => Optional(document.Objects.Find(row.Key)).Map(member => (member, row.Value))).Strict();
        return touched.Iter(static row => s_responses.Filter(response => row.Effects.HasFlag(response.Object)).Iter(response => response.Expire(row.Member)))
            .Return(modified ? touched.Filter(static row => (row.Effects & ~Effects.ExpireLayout) is not Effects.None) : [])
            .Iter(static row => row.Member.SetModificationInfo())
            .Return(s_responses.Filter(row => (response & row.Record) is not Effects.None))
            .Iter(row => row.Respond(document));
    }

    private static readonly Seq<(Effects Object, Effects Record, Action<IDocumentObject> Expire, Action<Document> Respond)> s_responses = [
        (Effects.ExpireLayout, Effects.ExpireLayout | Effects.InvalidateLayout, static target => {
            target.OnLayoutChanged();
            target.Attributes?.InvalidateLayout();
        }, static document => Optional(Editor.Instance?.Canvas).Filter(canvas => ReferenceEquals(canvas.Document, document)).Iter(static canvas => canvas.Invalidate())),
        (Effects.ExpireSolution, Effects.ExpireSolution | Effects.InvalidateSolution, static target => target.Expire(), Solutions.Schedule),
        (Effects.ExpireDisplay, Effects.ExpireDisplay | Effects.InvalidateDisplay, static target => target.OnDisplayChanged(), static document => document.Display.UpdateDisplay()),
    ];

    private IO<Option<HashMap<Guid, Guid>>> Perform(Document document, ActionList actions) {
        static IO<Option<HashMap<Guid, Guid>>> Changed(IO<Unit> edit) => edit.Map(static _ => Option<HashMap<Guid, Guid>>.None);

        return this switch {
            Place place => place.At.On(document).Bind(point => place.Source switch {
                ObjectSource.Instance { Object: var member } => Changed(IO.lift(() => PlaceObject(document, member, point, actions))),
                ObjectSource.Type type => Changed(IO.lift(() => Optional(ObjectProxies.FindById(type.IoId)?.Emit(type.Init.ValueUnsafe()))
                    .ToFin(Fault.Of(RhinoReason.Declined, type.IoId))
                    .Bind(target => PlaceObject(document, target, point, actions)))),
                ObjectSource.Value { Data: var data } => Changed(IO.lift(() => Optional(ObjectProxies.TryEmit<IParameter>(ObjectProxies.StandardParameterIoId(data.GetType())))
                    .ToFin(Fault.Of(RhinoReason.Mismatched, data.GetType()))
                    .Bind(parameter => {
                        parameter.PersistentDataWeak = Garden.ITreeFromIPears([Garden.IPear(data)]);
                        return PlaceObject(document, parameter, point, actions);
                    }))),
                ObjectSource.Stored { Snippet: var snippet } => IO.lift(() => FilePath.From(snippet.File))
                    .Bind(path => MergeFrom(document, new GrasshopperSource.OnDisk(path), point, default, actions)).Map(static mapping => Some(mapping)),
            }),
            Merge merge => merge.At.On(document).Bind(point => MergeFrom(document, merge.Source, point, merge.Connections, actions))
                .Map(static mapping => Some(mapping)),
            Change change => Changed(IO.lift(() => change.To.Apply(document, change.Objects.Find(document), actions))),
            Wire wire => Changed(IO.lift(() => wire.Edit.Apply(document, actions))),
            Sides sides => Changed(IO.lift(() => Member(document, sides.Component).Bind(_ => sides.Edit.Apply(sides.Component, actions)))),
            Assign assign => Changed(IO.lift(() => assign.Apply(document, actions))),
            Arrange arrange => Changed(IO.lift(() => ObjectPlacement.Arranged(document, arrange.Objects.Find(document), arrange.Placements, SnappingSettings.Current)
                .Iter(move => {
                    actions.Add(new PivotAction(move.Object));
                    move.Object.Attributes.Pivot = move.Pivot;
                }))),
            Effect effect => Changed(effect.Run(actions)),
        };
    }

    private static IO<HashMap<Guid, Guid>> MergeFrom(Document document, GrasshopperSource content, PointF point, PasteBehaviour connections, ActionList actions)
        => (from merged in content.Open(new Opening())
            from placed in IO.lift(() => {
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
            }).OnMainThread
            select placed).Bracket();

    internal static Fin<Unit> Member(Document document, IDocumentObject member)
        => Fault.Unless(member.Document == document && (ReferenceEquals(document.Objects.Find(member.InstanceId), member)
                || member is IPin pin && document.Objects.Pins.Any(held => ReferenceEquals(held, pin))),
            RhinoReason.Invalid, (document.Identity, member.InstanceId, member.Document?.Identity));

    internal static IO<T> Added<T>(Document document, T target) where T : IDocumentObject
        => IO.lift(() => Fault.Unless(document.Objects.Add(target), RhinoReason.Declined, target.Nomen.Name).Map(_ => target))
            | @catch(static error => error.HasException<LoggedException>(), error => IO.fail<T>(Fault.Of(RhinoReason.Declined, target.Nomen.Name, inner: error)));

    internal static Fin<Unit> PlaceObject(Document document, IDocumentObject member, PointF at, ActionList actions) {
        Fin<Unit> PlaceJumpPair(JumpObject jump) {
            jump.Attributes.Layout(Shape.Default);
            float offset = (jump.Attributes.Bounds.Width + SnappingSettings.Current.HorizontalGapSize) / 2f;
            Guid family = Guid.NewGuid();
            JumpObject twin = new() { Colour = jump.Colour, Family = family, Order = 1 };
            jump.Family = family;
            jump.Order = 0;
            PointF left = at.Move(-offset, 0f);
            PointF right = at.Move(offset, 0f);
            return Fault.Unless(document.Objects.Add(jump, left), RhinoReason.Declined, jump.Nomen.Name)
                .Bind(_ => Fault.Unless(document.Objects.Add(twin, right), RhinoReason.Declined, twin.Nomen.Name)
                    .MapFail(error => ignore(document.Objects.Remove(jump.InstanceId)).Return(error)))
                .Map(_ => {
                    jump.SetCreationInfo();
                    twin.SetCreationInfo();
                    actions.Add(new CreateObjectAction(jump));
                    actions.Add(new CreateObjectAction(twin));
                    return unit;
                });
        }

        return Try.lift(() => member switch {
            _ when !float.IsFinite(at.X) || !float.IsFinite(at.Y) => Fault.Of(RhinoReason.Invalid, at),
            _ when member.Document is not null || member.ParentObject is not null => Fault.Of(RhinoReason.Declined, member.InstanceId),
            _ when member.EntireFamily.Any(item => document.Objects.Contains(item.InstanceId, ObjectLevel.Both))
                => Fault.Of(RhinoReason.Repeated, member.InstanceId),
            JumpObject jump when jump.Family == Guid.Empty => PlaceJumpPair(jump),
            _ => Fault.Unless(document.Objects.Add(member, at), RhinoReason.Declined, member.Nomen.Name).Map(_ => {
                actions.Add(new CreateObjectAction(member));
                member.SetCreationInfo();
                return unit;
            }),
        }).Run()
            .MapFail(error => error.HasException<LoggedException>() ? Fault.Of(RhinoReason.Declined, member.Nomen.Name, inner: error) : error);
    }
}

public closed record WireEdit {
    public sealed record Between(WireEnds Endpoints, Func<IParameter, IParameter, WireEdit> Edit) : WireEdit;

    public sealed record Connect(IParameter Source, IParameter Target, int AtSource = int.MaxValue, int AtTarget = int.MaxValue) : WireEdit;

    public sealed record Disconnect(IParameter Source, IParameter Target) : WireEdit;

    public sealed record Insert(IParameter Parameter, Side Side, IParameter Inserted) : WireEdit;

    public sealed record Split(IParameter Source, IParameter Target, IParameter Inserted) : WireEdit {
        public PointF? At { get; init; }
    }

    public sealed record Splice(IParameter Middle) : WireEdit;

    public sealed record Retype(IParameter Relay) : WireEdit {
        public StateAspects Aspects { get; init; } = StateAspects.Revertable;
    }

    public sealed record Rename(IParameter Start, Side Side, string Name) : WireEdit;

    internal Fin<Unit> Apply(Document document, ActionList actions) {
        Seq<IParameter> Ends(Connections links) => Conversions.Rows(links.Forwards.Select(document.Objects.FindParameter));

        Fin<Unit> Floating(IParameter parameter)
            => DocumentEdit.Member(document, parameter).Bind(_ => Fault.Unless(parameter.Kind is Kind.Floating, RhinoReason.Invalid, (parameter.InstanceId, parameter.Kind)));

        Fin<Unit> Delete(IParameter parameter) => Fault.Unless(document.Methods.DeleteObjects([parameter], wires: null, actions) is 1, RhinoReason.Declined, parameter.InstanceId);

        Fin<WireData> Existing(IParameter source, IParameter target)
            => from left in DocumentEdit.Member(document, source)
               from right in DocumentEdit.Member(document, target)
               from found in WireData.TryCreate(source, target, out WireData wire) ? Fin.Succ(wire)
                   : Fault.Of(RhinoReason.Missing, (source.InstanceId, target.InstanceId))
               select found;

        Fin<Unit> Link(IParameter source, IParameter target, int atSource, int atTarget) {
            int Position(int requested, int current, int count)
                => (requested, current) switch {
                    (int.MaxValue, >= 0) => current,
                    (_, >= 0) => int.Clamp(requested, 0, count - 1),
                    _ => int.Clamp(requested, 0, count),
                };

            int output = source.Outputs.IndexOf(target.InstanceId);
            int input = target.Inputs.IndexOf(source.InstanceId);
            int left = Position(atSource, output, source.Outputs.Count);
            int right = Position(atTarget, input, target.Inputs.Count);
            bool connected = output >= 0;
            return (connected, input >= 0) switch {
                (true, true) when output == left && input == right => unit,
                (true, false) or (false, true) => Fault.Of(RhinoReason.Invalid, (source.InstanceId, target.InstanceId, output, input)),
                _ => Fault.Unless((!connected || Connections.Disconnect(source, target, actions))
                    && Connections.Connect(source, target, left, right, actions), RhinoReason.Declined, (source.InstanceId, target.InstanceId)),
            };
        }

        return this switch {
            Between held =>
                from source in Conversions.Required(document.Objects.FindParameter(held.Endpoints.Source), subject: held.Endpoints.Source)
                from target in Conversions.Required(document.Objects.FindParameter(held.Endpoints.Target), subject: held.Endpoints.Target)
                from edited in held.Edit(source, target).Apply(document, actions)
                select edited,
            Connect connect =>
                from source in DocumentEdit.Member(document, connect.Source)
                from target in DocumentEdit.Member(document, connect.Target)
                from distinct in Fault.Unless(connect.Source != connect.Target, RhinoReason.Invalid, connect.Source.InstanceId)
                from linked in Link(connect.Source, connect.Target, connect.AtSource, connect.AtTarget)
                select unit,
            Disconnect cut =>
                from wire in Existing(cut.Source, cut.Target)
                from removed in Fault.Unless(wire.TryDisconnect(document, actions), RhinoReason.Declined, wire)
                select unit,
            Insert insert =>
                from side in Conversions.Known(insert.Side)
                from located in DocumentEdit.Member(document, insert.Parameter)
                from ends in Conversions.Required(insert.Parameter.Attributes as IParameterAttributes, subject: insert.Parameter.Nomen.Name)
                from free in Unwired(insert.Inserted)
                from placed in InsertBetween(document, insert with { Side = side }, ends, actions)
                select unit,
            Split split =>
                from wire in Existing(split.Source, split.Target)
                from free in Unwired(split.Inserted)
                from position in split.At is { } point ? Fin.Succ(point) : Midpoint(split.Source, split.Target)
                from placed in DocumentEdit.PlaceObject(document, split.Inserted, position, actions)
                from removed in Fault.Unless(wire.TryDisconnect(document, actions), RhinoReason.Declined, wire)
                from first in Link(split.Source, split.Inserted, wire.SourceIndex, 0)
                from second in Link(split.Inserted, split.Target, 0, wire.TargetIndex)
                select unit,
            Splice { Middle: var middle } =>
                from located in Floating(middle)
                from sources in Ends(middle.Inputs).Traverse(source => Existing(source, middle).Map(_ => source)).As()
                from targets in Ends(middle.Outputs).Traverse(target => Existing(middle, target).Map(_ => target)).As()
                let sourceIds = toHashSet(sources.Map(static source => source.InstanceId))
                from paired in Fault.Unless(sources.Count > 0 && sources.Count == middle.Inputs.Count && targets.Count > 0
                    && targets.Count == middle.Outputs.Count && !targets.Exists(target => sourceIds.Contains(target.InstanceId)),
                    RhinoReason.Invalid, middle.InstanceId)
                from wired in (sources.Count, targets.Count) switch {
                    (1, 1) when sources[0].Outputs.IndexOf(targets[0].InstanceId) < 0 =>
                        Fault.Unless(Connections.CutOutMiddleMan(sources[0], middle, targets[0], actions), RhinoReason.Declined, middle.InstanceId),
                    _ => (from right in targets from left in sources select (Left: left, Right: right))
                        .FoldM(unit, (_, pair) => Link(pair.Left, pair.Right,
                            pair.Left.Outputs.IndexOf(pair.Right.InstanceId) >= 0 ? int.MaxValue : pair.Left.Outputs.IndexOf(middle.InstanceId),
                            pair.Right.Inputs.IndexOf(pair.Left.InstanceId) >= 0 ? int.MaxValue : pair.Right.Inputs.IndexOf(middle.InstanceId))).As(),
                }
                from deleted in Delete(middle)
                select unit,
            Retype { Relay: var relay, Aspects: var aspects } =>
                from located in Floating(relay)
                let sources = Ends(relay.Inputs)
                from typed in Conversions.Required(ObjectProxies.CreateOverlappingParameter(sources.IsEmpty ? Ends(relay.Outputs) : sources), subject: relay.InstanceId)
                from copied in Try.lift(() => {
                    typed.UserName = relay.UserName;
                    AbstractParameter.SiphonProperties(relay, typed, aspects);
                    return unit;
                }).Run()
                from placed in DocumentEdit.PlaceObject(document, typed, relay.Attributes.Bounds.Center, actions)
                from migrated in Transfer(document, relay, typed, Side.Input, actions)
                from forwarded in Transfer(document, relay, typed, Side.Output, actions)
                from deleted in Delete(relay)
                select unit,
            Rename rename =>
                from side in Conversions.Known(rename.Side)
                from located in DocumentEdit.Member(document, rename.Start)
                let chain = rename.Start.Cons(Reachability.From(Seq(rename.Start), members => members
                    .Filter(member => member == rename.Start || member.Kind is Kind.Floating)
                    .Bind(member => Ends(side switch {
                        Side.Input => member.Inputs,
                        Side.Output => member.Outputs,
                    })))).Strict()
                select chain.Filter(member => member.UserName != rename.Name).Iter(member => {
                    actions.Add(new RenameAction(member));
                    member.UserName = rename.Name;
                }),
        };
    }

    private static Fin<Unit> Unwired(IParameter parameter)
        => Fault.Unless(parameter.Document is null && parameter.ParentObject is null && parameter.Kind is Kind.Floating
            && parameter.Inputs.Count == 0 && parameter.Outputs.Count == 0, RhinoReason.Invalid, parameter.InstanceId);

    private static Fin<PointF> Midpoint(IParameter source, IParameter target)
        => (source.Attributes, target.Attributes) switch {
            (IParameterAttributes { Outlet: var outlet }, IParameterAttributes { Inlet: var inlet })
                => new PointF(float.Lerp(outlet.X, inlet.X, 0.5f), float.Lerp(outlet.Y, inlet.Y, 0.5f)),
            _ => Fault.Of(RhinoReason.Missing, (source.InstanceId, target.InstanceId)),
        };

    private static Fin<Unit> InsertBetween(Document document, Insert insert, IParameterAttributes ends, ActionList actions) {
        IParameter added = insert.Inserted;
        added.Attributes.Layout(Shape.Default);
        SizeF offset = new(SnappingSettings.Current.HorizontalGapSize + added.Attributes.Bounds.Width / 2f, 0f);
        (PointF point, IParameter source, IParameter target) = insert.Side switch {
            Side.Input => (ends.Inlet - offset, added, insert.Parameter),
            Side.Output => (ends.Outlet + offset, insert.Parameter, added),
        };
        return from placed in DocumentEdit.PlaceObject(document, added, point, actions)
               from moved in Transfer(document, insert.Parameter, added, insert.Side, actions)
               from linked in Fault.Unless(Connections.Connect(source, target, actions), RhinoReason.Declined, (source.InstanceId, target.InstanceId))
               select unit;
    }

    private static Fin<Unit> Transfer(Document document, IParameter original, IParameter replacement, Side side, ActionList actions)
        => from linked in toSeq((side switch {
            Side.Input => original.Inputs,
            Side.Output => original.Outputs,
        }).Forwards).Traverse(id => Conversions.Required(document.Objects.FindParameter(id), subject: id).Bind(other => {
            (IParameter source, IParameter target) = side is Side.Input ? (other, original) : (original, other);
            return WireData.TryCreate(source, target, out WireData wire) ? Fin.Succ((Other: other, Wire: wire))
                : Fault.Of(RhinoReason.Missing, (source.InstanceId, target.InstanceId));
        })).As()
           from moved in linked.FoldM(unit, (_, link) => {
               (IParameter source, IParameter target) = side is Side.Input ? (link.Other, replacement) : (replacement, link.Other);
               return Fault.Unless(link.Wire.TryDisconnect(document, actions)
                   && Connections.Connect(source, target, link.Wire.SourceIndex, link.Wire.TargetIndex, actions), RhinoReason.Declined, link.Wire);
           }).As()
           select unit;
}

public closed record SideEdit {
    public sealed record Add(IParameter Parameter, Side Side, int At) : SideEdit;

    public sealed record Remove(IParameter Parameter) : SideEdit;

    public sealed record Order(Side Side, Func<IParameter, double> Rank) : SideEdit;

    public sealed record Show(IParameter Parameter, bool Shown) : SideEdit;

    public sealed record Create(Side Side, int At) : SideEdit;

    internal Fin<Unit> Apply(Component component, ActionList actions) {
        ComponentParameters parameters = component.Parameters;
        return this switch {
            Add add when component.Document?.Objects.Contains(add.Parameter.InstanceId, ObjectLevel.Both) is true
                => Fault.Of(RhinoReason.Repeated, add.Parameter.InstanceId),
            Add add => Conversions.Known(add.Side).Map(side => side switch {
                Side.Input => fun(() => parameters.AddInput(add.Parameter, add.At, actions))(),
                Side.Output => fun(() => parameters.AddOutput(add.Parameter, add.At, actions))(),
            }),
            Remove { Parameter: var parameter } => (parameters.IndexOfInput(parameter), parameters.IndexOfOutput(parameter)) switch {
                ( >= 0 and var index, _) => RemoveAt(Side.Input, index),
                (_, >= 0 and var index) => RemoveAt(Side.Output, index),
                _ => Fault.Of(RhinoReason.OutOfRange, (component.InstanceId, parameter.InstanceId)),
            },
            Order order => Sort(order),
            Show show when component is ModularComponent modular => Seq(modular.ModularInputs, modular.ModularOutputs)
                .Choose(list => Conversions.Present(list.IndexOf(show.Parameter)).Map(index => (List: list, Index: index)))
                .Head.ToFin(Fault.Of(RhinoReason.OutOfRange, (component.InstanceId, show.Parameter.InstanceId)))
                .Bind(found => {
                    Action<int, ActionList> change = show.Shown ? found.List.Show : found.List.Hide;
                    change(found.Index, actions);
                    return Fault.Unless(found.List.IsVisible(found.Index) == show.Shown, RhinoReason.Declined, (component.InstanceId, show.Parameter.InstanceId, show.Shown));
                }),
            Show => Fault.Of(RhinoReason.Mismatched, component.Nomen.Name),
            Create create => Conversions.Known(create.Side).Bind(side =>
                Fault.Unless(component.CanCreateParameter(side, create.At), RhinoReason.Declined, (component.InstanceId, side, create.At))
                    .Map(_ => {
                        component.DoCreateParameter(side, create.At, actions);
                        return unit;
                    })),
        };

        Fin<Unit> RemoveAt(Side side, int index)
            => (component.SupportsVariableParameters, side) switch {
                (true, _) => Fault.Unless(component.CanRemoveParameter(side, index), RhinoReason.Declined, (component.InstanceId, side, index))
                    .Map(_ => {
                        component.DoRemoveParameter(side, index, actions);
                        return unit;
                    }),
                (false, Side.Input) => fun(() => parameters.RemoveInput(index, actions))(),
                (false, Side.Output) => fun(() => parameters.RemoveOutput(index, actions))(),
            };

        Fin<Unit> Sort(Order order)
            => Conversions.Known(order.Side).Bind(side => {
                double[] ranks = [.. (side is Side.Input ? parameters.Inputs : parameters.Outputs).Select(order.Rank)];
                return Fault.Unless(ranks.All(double.IsFinite), RhinoReason.Invalid, side).Map(_ => {
                    actions.Add(new ParameterOrderAction(component, side));
                    return side switch {
                        Side.Input => fun(() => parameters.SortInputs(ranks))(),
                        Side.Output => fun(() => parameters.SortOutputs(ranks))(),
                    };
                });
            });
    }
}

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
        => DocumentEdit.Exclusive(history.Document, IO.lift(() => history.FirstUndo is not null && fun(history.Undo)().Return(true)).OnMainThread);

    public static IO<bool> Redo(History history)
        => DocumentEdit.Exclusive(history.Document, IO.lift(() => history.FirstRedo is not null && fun(history.Redo)().Return(true)).OnMainThread);

    public static IO<Unit> Clear(History history)
        => DocumentEdit.Exclusive(history.Document, IO.lift(history.Clear).OnMainThread);

    public static IO<Unit> Restore(History history, Node node)
        => DocumentEdit.Exclusive(history.Document, (from held in IO.lift(() => Fault.Unless(node == history.Root || history.Root.IsDescendantNode(node), RhinoReason.Missing, node))
                                                     from restored in IO.lift(() => {
                                                         Action<Node> move = node.IsRoot || node.Record.State is Grasshopper2.Undo.State.Undo ? history.Undo : history.Redo;
                                                         move(node);
                                                     })
                                                     select unit).OnMainThread);

    public static IO<Unit> Withdraw(History history, Node node)
        => DocumentEdit.Exclusive(history.Document,
            IO.lift(() => history.Root.IsDescendantNode(node)).Bind(held => when(held, IO.lift(() => history.Remove(node))).As()).OnMainThread);
}
