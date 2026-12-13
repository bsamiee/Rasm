using System.Runtime.CompilerServices;
using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Diagnostics;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Skinning;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Doc;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentEdits {

    // --- [HISTORY]

    private static readonly Seq<(Effects Flag, Action<IDocumentObject> Apply)> s_responses = [
        (Effects.ExpireSolution, static target => target.Expire()),
        (Effects.ExpireLayout, static target => {
            target.OnLayoutChanged();
            target.Attributes?.InvalidateLayout();
        }),
        (Effects.ExpireDisplay, static target => target.OnDisplayChanged()),
    ];

    public static IO<T> Commit<T>(Document document, VerbNoun name, Func<ActionList, IO<T>> body)
        => IO.env.Bind(IO<T> (EnvIO environment) => (from actions in IO.lift(static () => ActionList.Empty)
                                                     let closed = fun((Action<Record> close) => IO.lift(() => Optional(actions.ToRecord(name)).Iter(record => {
                                                         close(record);
                                                         document.File.AutoSave(toSeq(actions.Actions).Fold(AutoSaveReason.Unspecified, static (reason, action) => reason | action switch {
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
                                                         }));
                                                         AutoResponse(document.Undo, record.Response);
                                                     })))
                                                     from value in IO.lift(() => body(actions)).Flatten().Scoped(environment).Catch(IO<T> (Error error) =>
                                                                                     closed(record => record.Undo(document)).MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<T>(error))
                                                     from committed in closed(record => {
                                                         document.Undo.Do(record);
                                                         toSeq(actions.Actions.OfType<ObjectAction>().AggregateBy(static action => action.Id, Effects.None, static (held, action) => held | action.Response))
                                                             .Iter(entry => Optional(document.Objects.Find(entry.Key)).Iter(target => {
                                                                 s_responses.Filter(row => entry.Value.HasFlag(row.Flag)).Iter(row => row.Apply(target));
                                                                 Modified(target, entry.Value);
                                                             }));
                                                     })
                                                     select value).Uninterruptible());

    public static IO<Unit> Assign<T>(Parameter<T> parameter, Tree<T> data, VerbNoun name)
        => Located(parameter).Bind(document => Commit(document, name, actions => IO.lift(() => {
            actions.Add(new PersistentDataAction(parameter, Guid.Empty));
            parameter.Set(data);
        })));

    public static IO<IO<Unit>> Recorded(IDocumentObject owner, Record record)
        => IO.lift(() => Optional(owner.Document).Bind(document => {
            document.Undo.Do(record);
            Modified(owner, record.Response);
            return Optional(document.Undo.FirstUndo).Filter(node => ReferenceEquals(node.Record, record)).Map(node => IO.lift(() => document.Undo.Remove(node)));
        }).IfNone(unitIO));

    public static IO<Unit> Restore(History history, Node node)
        => iff(IO.lift(() => node.IsRoot || node.Record.State is Grasshopper2.Undo.State.Undo), IO.lift(() => history.Undo(node)), IO.lift(() => history.Redo(node))).As();

    private static Unit Modified(IDocumentObject target, Effects response)
        => Conversions.Present(response is not Effects.ExpireLayout, target).Iter(static member => member.SetModificationInfo());

    public static IO<Seq<(Node Node, Grasshopper2.Undo.Action Action)>> Actions(History history)
        => IO.lift(() => (toSeq(history.CentralUndoSequence) + toSeq(history.CentralRedoSequence))
            .Bind(static node => LanguageExt.Seq.repeat(node, node.Record.Count))
            .Zip(toSeq(history.UndoActions) + toSeq(history.RedoActions), static (node, action) => (Node: node, Action: action))
            .Strict());

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern void AutoResponse(History history, Effects response);

    // --- [OBJECTS]

    public static IO<T> Add<T>(Document document, T target) where T : IDocumentObject
        => IO.lift(() => Fault.Unless(document.Objects.Add(target), RhinoReason.Declined, target.Nomen.Name).Map(_ => target))
        | @catch(static error => error.HasException<LoggedException>(), error => IO.fail<T>(Fault.Of(RhinoReason.Declined, target.Nomen.Name, inner: error)));

    // --- [GRAPHS]

    public static IO<Unit> Connect(IParameter source, IParameter target, ActionList actions, int atSource = int.MaxValue, int atTarget = int.MaxValue)
        => from shared in IO.lift(() => Fault.Unless(source.Document is not null && source.Document == target.Document, RhinoReason.Invalid, (source.Nomen.Name, target.Nomen.Name)))
           from held in IO.lift(() => (Source: source.Outputs.IndexOf(target.InstanceId), Target: target.Inputs.IndexOf(source.InstanceId)))
           let whole = held.Source >= 0 && held.Target >= 0
           let order = (
               Source: atSource == int.MaxValue && held.Source >= 0 ? held.Source : int.Clamp(atSource, 0, source.Outputs.Count - (held.Source >= 0 ? 1 : 0)),
               Target: atTarget == int.MaxValue && held.Target >= 0 ? held.Target : int.Clamp(atTarget, 0, target.Inputs.Count - (held.Target >= 0 ? 1 : 0)))
           from wired in when(!whole || held != order,
               when(whole, IO.lift(() => actions.Add(new DisconnectAction(source, target)))).As()
               >> Products.Accepted(() => Connections.Connect(source, target, order.Source, order.Target, actions))).As()
           select unit;

    public static IO<IParameter> Intercept(IParameter parameter, Side side, IParameter inserted, ActionList actions)
        => from document in Located(parameter)
           from ends in IO.lift(Conversions.Required(parameter.Attributes as IParameterAttributes, subject: parameter.Nomen.Name))
           from offset in IO.lift(() => {
               inserted.Attributes.Layout(Shape.Default);
               return new SizeF(SnappingSettings.Current.HorizontalGapSize + (inserted.Attributes.Bounds.Width / 2f), 0f);
           })
           let placed = side switch {
               Side.Input => (At: ends.Inlet - offset, Wired: IO.lift(() => ignore(Connections.MigrateAllInputs(parameter, inserted, actions))) >> Connect(inserted, parameter, actions)),
               Side.Output => (At: ends.Outlet + offset, Wired: Replaced(document, parameter, inserted, actions) >> Connect(parameter, inserted, actions)),
           }
           from dropped in IO.lift(Fault.Unless(document.Methods.DropObject(inserted, placed.At, actions), RhinoReason.Declined, inserted.Nomen.Name))
           from wired in placed.Wired
           select inserted;

    public static IO<Unit> Splice(IParameter middle, ActionList actions)
        => from document in Floating(middle)
           from ends in IO.lift(() => (Sources: Ends(document, middle.Inputs), Targets: Ends(document, middle.Outputs)))
           from paired in IO.lift(Fault.Unless(!ends.Sources.IsEmpty && !ends.Targets.IsEmpty, RhinoReason.Invalid, middle.Nomen.Name))
           from wired in (from right in ends.Targets from left in ends.Sources select (Left: left, Right: right))
               .TraverseM(link => Connect(link.Left, link.Right, actions, link.Left.Outputs.IndexOf(middle.InstanceId), link.Right.Inputs.IndexOf(middle.InstanceId))).As()
           from deleted in IO.lift(() => ignore(document.Methods.DeleteObjects([middle], wires: null, actions)))
           select unit;

    public static IO<IParameter> Retype(IParameter relay, ActionList actions)
        => from document in Floating(relay)
           from typed in IO.lift(() => ObjectProxies.CreateOverlappingParameter(Ends(document, relay.Inputs) is { IsEmpty: false } sources ? sources : Ends(document, relay.Outputs)))
           from copied in IO.lift(() => {
               typed.UserName = relay.UserName;
               AbstractParameter.SiphonProperties(relay, typed, StateAspects.Revertable);
           })
           from dropped in IO.lift(Fault.Unless(document.Methods.DropObject(typed, relay.Attributes.Bounds.Center, actions), RhinoReason.Declined, typed.Nomen.Name))
           from migrated in IO.lift(() => ignore(Connections.MigrateAllInputs(relay, typed, actions))) >> Replaced(document, relay, typed, actions)
           from deleted in IO.lift(() => ignore(document.Methods.DeleteObjects([relay], wires: null, actions)))
           select typed;

    public static IO<Unit> Rename(IParameter start, Side side, string userName, ActionList actions)
        => from document in Located(start)
           from members in IO.lift(() => start.Cons(Traversals.Reached(Seq(start), member =>
               member == start || member.Kind is Kind.Floating ? Ends(document, side switch { Side.Input => member.Inputs, Side.Output => member.Outputs }) : [])).Strict())
           from renamed in IO.lift(() => members.Iter(member => {
               actions.Add(new RenameAction(member));
               member.UserName = userName;
           }))
           select unit;

    private static IO<Document> Located(IDocumentObject target)
        => IO.lift(() => Conversions.Required(target.Document, subject: target.Nomen.Name));

    private static IO<Document> Floating(IParameter parameter)
        => from document in Located(parameter)
           from floating in IO.lift(Fault.Unless(parameter.Kind is Kind.Floating, RhinoReason.Invalid, parameter.Kind))
           select document;

    private static IO<Unit> Replaced(Document document, IParameter source, IParameter replacement, ActionList actions)
        => IO.lift(() => Ends(document, source.Outputs).Iter(target => ignore(Connections.ReplaceSource(source, replacement, target, actions))));

    private static Seq<IParameter> Ends(Document document, Connections connections)
        => Conversions.Rows(connections.Forwards.Select(document.Objects.FindParameter));
}
