using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Diagnostics;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Skinning;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Canvases;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Documents;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ObjectSource {
    public sealed record Instance(IDocumentObject Object) : ObjectSource;

    public sealed record Type(Guid IoId) : ObjectSource {
        public Option<string> Init { get; init; }
    }

    public sealed record Value(object Data) : ObjectSource;

    public sealed record Stored(Snippet Snippet) : ObjectSource;
}

public closed record WireEdit {
    public sealed record Connect(IParameter Source, IParameter Target, int AtSource = int.MaxValue, int AtTarget = int.MaxValue) : WireEdit;

    public sealed record Disconnect(IParameter Source, IParameter Target) : WireEdit;

    public sealed record Insert(IParameter Parameter, Side Side, IParameter Inserted) : WireEdit;

    public sealed record Splice(IParameter Middle) : WireEdit;

    public sealed record Retype(IParameter Relay) : WireEdit;

    public sealed record Rename(IParameter Start, Side Side, string Name) : WireEdit;
}

public closed record SideEdit {
    public sealed record Add(IParameter Parameter, Side Side, int At) : SideEdit;

    public sealed record Remove(IParameter Parameter) : SideEdit;

    public sealed record Order(Side Side, Func<IParameter, int> Rank) : SideEdit;

    public sealed record Show(IParameter Parameter, bool Shown) : SideEdit;

    public sealed record Create(Side Side, int At) : SideEdit;
}

public sealed record Applied(Seq<IDocumentObject> Placed, Option<Node> Node) {
    internal Option<History> History { get; init; }
    internal bool Owned { get; init; }

    public IO<bool> Withdraw
        => (from history in History
            from node in Node
            where Owned
            select from newest in IO.lift(() => history.FirstUndo == node)
                   from withdrawn in when(newest, IO.lift(history.Undo) >> DocumentHistory.Withdraw(history, node)).As()
                   select newest)
            .IfNone(IO.pure(value: false));
}

public closed record DropPoint {
    public sealed record Given(PointF Point) : DropPoint;

    public sealed record Cursor : DropPoint;

    public static implicit operator DropPoint(PointF point) => new Given(point);

    internal IO<PointF> On(Document document)
        => this switch {
            Given { Point: var point } => IO.pure(point),
            Cursor => IO.lift(() => Optional(Editor.Instance?.Canvas)
                .Filter(canvas => ReferenceEquals(canvas.Document, document))
                .ToFin(Fault.Of(RhinoReason.Unavailable, (nameof(Cursor), document.Identity)))
                .Map(static canvas => canvas.Map(Eto.Forms.Mouse.Position, Grasshopper2.UI.Flex.CoordinateSystem.Screen, Grasshopper2.UI.Flex.CoordinateSystem.Content))),
        };
}

public closed record DocumentEdit {
    public sealed record Place(ObjectSource Source, DropPoint At) : DocumentEdit;

    public sealed record Merge(GrasshopperSource Source, DropPoint At) : DocumentEdit;

    public sealed record Change(ObjectQuery Objects, ObjectChange To) : DocumentEdit;

    public sealed record Wire(WireEdit Edit) : DocumentEdit;

    public sealed record Sides(Component Component, SideEdit Edit) : DocumentEdit;

    public sealed record Assign(IParameter Parameter, ITree Data) : DocumentEdit {
        public Guid Gesture { get; init; } = Guid.NewGuid();
    }

    public sealed record Arrange(ObjectQuery Objects, params Seq<ObjectPlacement> Placements) : DocumentEdit;

    public sealed record Effect(Func<ActionList, IO<Unit>> Run) : DocumentEdit;

    // --- [RESPONSES]

    private static readonly Seq<(Effects Object, Effects Record, Action<IDocumentObject> Expire, Action<Document> Respond)> s_responses = [
        (Effects.ExpireSolution, Effects.ExpireSolution | Effects.InvalidateSolution, static target => target.Expire(), static document => _ = document.Solution.Start()),
        (Effects.ExpireLayout, Effects.ExpireLayout | Effects.InvalidateLayout, static target => {
            target.OnLayoutChanged();
            target.Attributes?.InvalidateLayout();
        }, static _ => Optional(Editor.Instance).Iter(static editor => editor.Canvas.Invalidate())),
        (Effects.ExpireDisplay, Effects.ExpireDisplay | Effects.InvalidateDisplay, static target => target.OnDisplayChanged(), static document => document.Display.UpdateDisplay()),
    ];

    // --- [APPLICATION]

    public static IO<Applied> Apply(Document document, VerbNoun name, params Seq<DocumentEdit> edits)
        => IO.liftVAsync(environment =>
            (from actions in IO.lift(static () => ActionList.Empty)
             from edited in edits.MapM(edit => edit.Performed(document, actions))
                 .Scoped(Some(environment))
                 .Catch(IO<Seq<Unit>> (Error error) => IO.lift(() => Optional(actions.ToRecord(name)).Iter(record => record.Undo(document)))
                     .MapFail(failed => Error.Many(error, failed))
                     .Bind(_ => IO.fail<Seq<Unit>>(error)))
                 .As()
             from record in IO.lift(() => Optional(actions.ToRecord(name)))
             from applied in record.Match(Some: held => Recorded(document, actions, held), None: static () => IO.pure(new Applied([], None)))
             select applied).OnMainThread.RunAsync(CancellationToken.None));

    internal static IO<T> Added<T>(Document document, T target) where T : IDocumentObject => Dropped(target.Nomen.Name, () => document.Objects.Add(target)).Map(_ => target);

    private IO<Unit> Performed(Document document, ActionList actions)
        => this switch {
            Place { Source: var source, At: var at } => at.On(document).Bind(point => Placed(document, source, point, actions)),
            Merge { Source: var source, At: var at } => at.On(document).Bind(point => Merged(document, source, point, actions)),
            Change { Objects: var objects, To: var to } => to.Applied(document, objects.Find(document), actions),
            Wire { Edit: var wire } => Wired(document, wire, actions),
            Sides { Component: var component, Edit: var edit } => Sided(component, edit, actions),
            Assign { Parameter: var parameter, Data: var data } assign => IO.lift(() => {
                actions.Add(new PersistentDataAction(parameter, assign.Gesture));
                parameter.PersistentDataWeak = data;
            }),
            Arrange { Objects: var objects, Placements: var placements } =>
                from moves in IO.lift(() => ObjectPlacement.Arranged(document, objects.Find(document), placements, SnappingSettings.Current))
                from moved in IO.lift(() => moves.Iter(move => {
                    actions.Add(new PivotAction(move.Object));
                    move.Object.Attributes.Pivot = move.Pivot;
                }))
                select unit,
            Effect { Run: var run } => run(actions),
        };

    private static IO<Unit> Placed(Document document, ObjectSource source, PointF at, ActionList actions)
        => source switch {
            ObjectSource.Instance { Object: var member } => Dropped(member.Nomen.Name, () => document.Methods.DropObject(member, at, actions)),
            ObjectSource.Type { IoId: var id } type => Dropped(id, () => document.Methods.DropObject((id, type.Init.ValueUnsafe()), at, actions)),
            ObjectSource.Value { Data: var data } =>
                from parameter in IO.lift(() => Optional(ObjectProxies.TryEmit<IParameter>(ObjectProxies.StandardParameterIoId(data.GetType())))
                    .ToFin(Fault.Of(RhinoReason.Mismatched, data.GetType())))
                from held in IO.lift(() => { parameter.PersistentDataWeak = Garden.ITreeFromIPears([Garden.IPear(data)]); })
                from dropped in Dropped(parameter.Nomen.Name, () => document.Methods.DropObject(parameter, at, actions))
                select unit,
            ObjectSource.Stored { Snippet: var snippet } => Dropped(snippet.Nomen.Name, () => document.Methods.DropSnippet(snippet, at, actions)),
        };

    private static IO<Unit> Merged(Document document, GrasshopperSource source, PointF at, ActionList actions)
        => (from merged in source.Open(new Opening())
            from laid in IO.lift(() => toSeq(merged.Objects.Attributes).Filter(static attributes => attributes.Bounds.IsEmpty).Iter(static attributes => attributes.Layout(Shape.Default)))
            let offset = at - merged.Objects.AttributeBounds.Center
            from renewed in IO.lift(() => merged.Objects.ChangeAllIds())
            from moved in IO.lift(() => toSeq(merged.Objects.PrimaryAndSecondary).Iter(member => member.Attributes.Pivot += offset))
            from absorbed in IO.lift(() => document.Objects.Absorb(merged.Objects, reinstateInputs: false, reinstateOutputs: false, actions))
            select unit).Bracket();

    private static IO<Applied> Recorded(Document document, ActionList actions, Record held)
        => from prior in IO.lift(() => Optional(document.Undo.FirstUndo))
           from done in IO.lift(() => document.Undo.Do(held))
           from node in IO.lift(() => Optional(document.Undo.FirstUndo))
           from touched in IO.lift(() => toSeq(actions.Actions.OfType<ObjectAction>().AggregateBy(static action => action.Id, Effects.None, static (effects, action) => effects | action.Response))
               .Choose(entry => Optional(document.Objects.Find(entry.Key)).Map(target => (Target: target, Effects: entry.Value)))
               .Strict())
           from expired in IO.lift(() => touched.Iter(static entry => s_responses.Filter(row => entry.Effects.HasFlag(row.Object)).Iter(row => row.Expire(entry.Target))))
           from modified in IO.lift(() => touched
               .Filter(static entry => (entry.Effects & ~Effects.ExpireLayout) is not Effects.None)
               .Iter(static entry => entry.Target.SetModificationInfo()))
           from answered in IO.lift(() => s_responses.Filter(row => (held.Response & row.Record) is not Effects.None).Iter(row => row.Respond(document)))
           from saved in IO.lift(() => document.File.AutoSave(actions.Actions.Aggregate(AutoSaveReason.Unspecified, static (reason, action) => reason | action switch {
               CreateObjectAction => AutoSaveReason.ObjectAdded,
               DeleteObjectAction => AutoSaveReason.ObjectRemoved,
               ReplaceObjectAction => AutoSaveReason.ObjectAdded | AutoSaveReason.ObjectRemoved,
               ConnectAction => AutoSaveReason.WireAdded,
               DisconnectAction => AutoSaveReason.WireRemoved,
               PinAttachAction or PinDetachAction => AutoSaveReason.PinChanged,
               ObjectActivityAction => AutoSaveReason.ObjectEnabled,
               ParameterModifierAction => AutoSaveReason.ModifiersChanged,
               ExpressionEnabledAction or ExpressionTextAction => AutoSaveReason.ExpressionChanged,
               _ => AutoSaveReason.ObjectChanged,
           })))
           select new Applied(toSeq(actions.Actions.OfType<CreateObjectAction>()).Choose(action => Optional(document.Objects.Find(action.InstanceId))).Strict(), node) {
               History = Some(document.Undo),
               Owned = node != prior,
           };

    // --- [WIRING]

    private static IO<Unit> Wired(Document document, WireEdit edit, ActionList actions)
        => edit switch {
            WireEdit.Connect connect => Connected(connect.Source, connect.Target, actions, connect.AtSource, connect.AtTarget),
            WireEdit.Disconnect { Source: var source, Target: var target } => Products.Accepted(() => Connections.Disconnect(source, target, actions)),
            WireEdit.Insert { Parameter: var parameter, Side: var side, Inserted: var inserted } =>
                from located in Located(parameter)
                from ends in IO.lift(Conversions.Required(parameter.Attributes as IParameterAttributes, subject: parameter.Nomen.Name))
                from laid in IO.lift(() => inserted.Attributes.Layout(Shape.Default))
                let offset = new SizeF(SnappingSettings.Current.HorizontalGapSize + inserted.Attributes.Bounds.Width / 2f, 0f)
                let placed = Inserting(side, parameter, inserted, (Inlet: ends.Inlet - offset, Outlet: ends.Outlet + offset), actions)
                from dropped in Dropped(inserted.Nomen.Name, () => located.Methods.DropObject(inserted, placed.At, actions))
                from wired in placed.Wired
                select unit,
            WireEdit.Splice { Middle: var middle } =>
                from located in Floating(middle)
                let ends = (Sources: Ends(located, middle.Inputs), Targets: Ends(located, middle.Outputs))
                from paired in IO.lift(Fault.Unless(!ends.Sources.IsEmpty && !ends.Targets.IsEmpty, RhinoReason.Invalid, middle.Nomen.Name))
                from wired in (from right in ends.Targets from left in ends.Sources select (Left: left, Right: right))
                    .MapM(link => Connected(link.Left, link.Right, actions, link.Left.Outputs.IndexOf(middle.InstanceId), link.Right.Inputs.IndexOf(middle.InstanceId)))
                from deleted in IO.lift(() => document.Methods.DeleteObjects([middle], wires: null, actions))
                select unit,
            WireEdit.Retype { Relay: var relay } =>
                from located in Floating(relay)
                let sources = Ends(located, relay.Inputs)
                from typed in IO.lift(() => ObjectProxies.CreateOverlappingParameter(sources.IsEmpty ? Ends(located, relay.Outputs) : sources))
                from copied in IO.lift(() => {
                    typed.UserName = relay.UserName;
                    AbstractParameter.SiphonProperties(relay, typed, StateAspects.Revertable);
                })
                from dropped in Dropped(typed.Nomen.Name, () => located.Methods.DropObject(typed, relay.Attributes.Bounds.Center, actions))
                from inputs in IO.lift(() => Connections.MigrateAllInputs(relay, typed, actions))
                from outputs in IO.lift(() => Connections.MigrateAllOutputs(relay, typed, actions))
                from deleted in IO.lift(() => located.Methods.DeleteObjects([relay], wires: null, actions))
                select unit,
            WireEdit.Rename { Start: var start, Side: var side, Name: var userName } =>
                from located in Located(start)
                let linked = side switch {
                    Side.Input => new Func<IParameter, Connections>(static member => member.Inputs),
                    Side.Output => new Func<IParameter, Connections>(static member => member.Outputs),
                }
                from members in IO.lift(() => start.Cons(Reachability.From(Seq(start), members => members
                    .Filter(member => member == start || member.Kind is Kind.Floating)
                    .Bind(member => Ends(located, linked(member))))).Strict())
                from renamed in IO.lift(() => members.Iter(member => {
                    actions.Add(new RenameAction(member));
                    member.UserName = userName;
                }))
                select unit,
        };

    private static (PointF At, IO<Unit> Wired) Inserting(Side side, IParameter parameter, IParameter inserted, (PointF Inlet, PointF Outlet) at, ActionList actions)
        => side switch {
            Side.Input => (at.Inlet, IO.lift(() => ignore(Connections.MigrateAllInputs(parameter, inserted, actions))).Bind(_ => Connected(inserted, parameter, actions))),
            Side.Output => (at.Outlet, IO.lift(() => ignore(Connections.MigrateAllOutputs(parameter, inserted, actions))).Bind(_ => Connected(parameter, inserted, actions))),
        };

    private static IO<Unit> Connected(IParameter source, IParameter target, ActionList actions, int atSource = int.MaxValue, int atTarget = int.MaxValue)
        => from shared in IO.lift(() => Fault.Unless(source.Document is { } owner && owner == target.Document, RhinoReason.Invalid, (source.Nomen.Name, target.Nomen.Name)))
           from held in IO.lift(() => (Source: source.Outputs.IndexOf(target.InstanceId), Target: target.Inputs.IndexOf(source.InstanceId)))
           let whole = held is { Source: >= 0, Target: >= 0 }
           let order = (Source: Position(atSource, held.Source, source.Outputs.Count), Target: Position(atTarget, held.Target, target.Inputs.Count))
           from wired in when(!whole || held != order,
               when(whole, IO.lift(() => actions.Add(new DisconnectAction(source, target)))).As()
               >> Products.Accepted(() => Connections.Connect(source, target, order.Source, order.Target, actions))).As()
           select unit;

    private static int Position(int requested, int current, int count)
        => (requested, current) switch {
            (int.MaxValue, >= 0) => current,
            (_, >= 0) => int.Clamp(requested, 0, count - 1),
            _ => int.Clamp(requested, 0, count),
        };

    // --- [SIDES]

    private static IO<Unit> Sided(Component component, SideEdit edit, ActionList actions)
        => edit switch {
            SideEdit.Add { Parameter: var parameter, Side: Side.Input, At: var at } => IO.lift(() => component.Parameters.AddInput(parameter, at, actions)),
            SideEdit.Add { Parameter: var parameter, Side: Side.Output, At: var at } => IO.lift(() => component.Parameters.AddOutput(parameter, at, actions)),
            SideEdit.Remove { Parameter: var parameter } =>
                from side in IO.lift(Fin<(Side Side, int Index)> () => (component.Parameters.IsInput(parameter), component.Parameters.IsOutput(parameter)) switch {
                    (true, _) => (Side.Input, component.Parameters.IndexOfInput(parameter)),
                    (_, true) => (Side.Output, component.Parameters.IndexOfOutput(parameter)),
                    (false, false) => Fault.Of(RhinoReason.OutOfRange, (component.Nomen.Name, parameter.Nomen.Name)),
                })
                from removed in (component.SupportsVariableParameters, side.Side) switch {
                    (true, _) => IO.lift(() => Fault.Unless(component.CanRemoveParameter(side.Side, side.Index), RhinoReason.Declined, (component.Nomen.Name, side.Side, side.Index)))
                        >> IO.lift(() => component.DoRemoveParameter(side.Side, side.Index, actions)),
                    (false, Side.Input) => IO.lift(() => component.Parameters.RemoveInput(parameter, actions)),
                    (false, Side.Output) => IO.lift(() => component.Parameters.RemoveOutput(parameter, actions)),
                }
                select unit,
            SideEdit.Order { Side: var side, Rank: var rank } =>
                from recorded in IO.lift(() => actions.Add(new ParameterOrderAction(component, side)))
                from sorted in side switch {
                    Side.Input => IO.lift(() => component.Parameters.SortInputs(component.Parameters.Inputs.Select(rank).ToArray())),
                    Side.Output => IO.lift(() => component.Parameters.SortOutputs(component.Parameters.Outputs.Select(rank).ToArray())),
                }
                select unit,
            SideEdit.Show { Parameter: var parameter, Shown: var shown } when component is ModularComponent modular =>
                from found in IO.lift(() => Seq(modular.ModularInputs, modular.ModularOutputs)
                    .Choose(list => Conversions.Present(list.IndexOf(parameter)).Map(index => (List: list, Index: index)))
                    .Head
                    .ToFin(Fault.Of(RhinoReason.OutOfRange, (component.Nomen.Name, parameter.Nomen.Name))))
                from toggled in IO.lift(shown ? () => found.List.Show(found.Index, actions) : () => found.List.Hide(found.Index, actions))
                select unit,
            SideEdit.Show => IO.fail<Unit>(Fault.Of(RhinoReason.Mismatched, component.Nomen.Name)),
            SideEdit.Create { Side: var side, At: var at } =>
                from allowed in IO.lift(() => Fault.Unless(component.CanCreateParameter(side, at), RhinoReason.Declined, (component.Nomen.Name, side, at)))
                from created in IO.lift(() => component.DoCreateParameter(side, at, actions))
                select unit,
        };

    // --- [PLACEMENT]

    private static IO<Unit> Dropped(object subject, Func<bool> drop)
        => IO.lift(() => Fault.Unless(drop(), RhinoReason.Declined, subject))
        | @catch(static error => error.HasException<LoggedException>(), error => IO.fail<Unit>(Fault.Of(RhinoReason.Declined, subject, inner: error)));

    private static IO<Document> Located(IDocumentObject target) => IO.lift(() => Conversions.Required(target.Document, subject: target.Nomen.Name));

    private static IO<Document> Floating(IParameter parameter)
        => from document in Located(parameter)
           from floating in IO.lift(Fault.Unless(parameter.Kind is Kind.Floating, RhinoReason.Invalid, parameter.Kind))
           select document;

    private static Seq<IParameter> Ends(Document document, Connections connections) => Conversions.Rows(connections.Forwards.Select(document.Objects.FindParameter));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentHistory {
    public static IO<Seq<(Node Node, Grasshopper2.Undo.Action Action)>> Actions(History history)
        => IO.lift(() => (toSeq(history.CentralUndoSequence) + toSeq(history.CentralRedoSequence))
            .Bind(static node => LanguageExt.Seq.repeat(node, node.Record.Count))
            .Zip(toSeq(history.UndoActions) + toSeq(history.RedoActions), static (node, action) => (Node: node, Action: action))
            .Strict());

    public static IO<Unit> Restore(History history, Node node)
        => iff(
            IO.lift(() => node.IsRoot || node.Record.State is Grasshopper2.Undo.State.Undo),
            IO.lift(() => history.Undo(node)),
            IO.lift(() => history.Redo(node))).As();

    public static IO<Unit> Withdraw(History history, Node node)
        => IO.lift(() => history.Root.IsDescendantNode(node)).Bind(held => when(held, IO.lift(() => history.Remove(node))).As());
}
