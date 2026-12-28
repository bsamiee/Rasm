using System.Linq.Expressions;
using System.Reflection;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CanvasRestriction {
    internal static IO<Unit> Of(Canvas canvas, Seq<Expression<Func<CanvasActions, bool>>> denied)
        => from actions in IO.lift(() => canvas.AllowedActions)
           from permissions in IO.lift(() => denied.Traverse(static Fin<PropertyInfo> (permission) => permission.Body is MemberExpression { Member: PropertyInfo { CanWrite: true } property }
               ? property : Fault.Of(RhinoReason.Unsupported, permission)).As())
           from barred in toSeq(permissions.Distinct()).MapM(property => Scopes.Changed(() => property.GetValue(actions) is true, value => property.SetValue(actions, value), value: false))
           from objects in unless(actions.AllowObjectSelect, Scopes.Changed(() => canvas.WindowSelectObjects, value => canvas.WindowSelectObjects = value, value: false)
               >> Scopes.Changed(() => canvas.WindowSelectGroups, value => canvas.WindowSelectGroups = value, value: false)).As()
           from wires in unless(actions.AllowObjectSelect && actions.AlloWireSelect,
               Scopes.Changed(() => canvas.WindowSelectWires, value => canvas.WindowSelectWires = value, value: false)).As()
           from dragging in unless(actions.AllowDrag, Dragging(canvas)).As()
           from guard in Scopes.Acquired(IO.lift(() => Guarded(canvas)), guard => IO.lift(() => canvas.PopFocus(guard)))
           from over in IO.lift(static () => Ref(Option<IResponsive>.None))
           let leave = over.Exchange(static _ => None).Bind(static held => IO.lift(() => held.Iter(static prior => prior.Responder.MouseLeave())))
           from cleared in Scopes.Released(leave)
           from left in HostEvent.Of<MouseEventArgs>(handler => canvas.MouseLeave += handler, handler => canvas.MouseLeave -= handler).Within(_ => leave)
           from hovering in HostEvent.Of<MouseEventArgs>(handler => canvas.MouseMove += handler, handler => canvas.MouseMove -= handler)
               .Within(args => {
                   ResponseMouseArgs mouse = new(canvas, args);
                   Option<IResponsive> next = args.Buttons is MouseButtons.None && ReferenceEquals(canvas.FocusObject, guard)
                       ? Optional(canvas.ResponsivesBackwards.FirstOrDefault(item => item.Responder.IsCoincident(mouse.ControlLocation, mouse.ContentLocation)))
                       : None;
                   return over.Exchange(_ => next).Bind(prior => IO.lift(() => {
                       prior.Filter(item => !next.Exists(target => ReferenceEquals(target, item))).Iter(static item => item.Responder.MouseLeave());
                       next.Iter(item => item.Responder.MouseOver(mouse));
                   }));
               })
           from menu in Optional(Editor.Instance).Filter(editor => ReferenceEquals(editor.Canvas, canvas))
               .Map(editor => IO.lift(Conversions.Cast<EditorMainMenu>(editor.Menu)).Bind(host => Disabled(host, actions))).IfNone(unitIO)
           select unit;

    private static IO<Unit> Dragging(Canvas canvas)
        => canvas.InDocument(document => Scopes.Changed(
            () => canvas.ViewportDragging,
            value => ignore(ReferenceEquals(document, canvas.Document)
                ? (canvas.ViewportDragging = value)
                : (document.ViewportDragging = value)), value: false));

    private static ResponseHooks Guarded(Canvas canvas) {
        ResponseHooks guard = new();
        guard.KeyDownHook += args => args is { IsChar: true, Key: Keys.Delete or Keys.Backspace }
            && DeletesRestricted(canvas.AllowedActions) && canvas.Document is { } document &&
            !document.Objects.Forwards.Any(static item => item.Attributes is IResponsive { Responder.HasFocus: true })
                ? ignore(Session.Run(DeleteRestricted(document, canvas.AllowedActions))).Return(Response.Handled)
                : Response.Ignored;
        guard.MouseDownHook += args => args.Buttons is MouseButtons.Primary
            && ((canvas.CursorMode is CursorMode.EditActive && !canvas.AllowedActions.AllowObjectResponse)
                || (!canvas.AllowedActions.AlloWireSelect && canvas.ResolvePick(args.ContentLocation, includeGrips: false, includeForeground: true, includeBackground: true, includeWires: true, recursive: true).Kind is Pick.Wire))
            ? Response.Handled
            : Response.Ignored;
        canvas.PushFocus(guard);
        return guard;
    }

    private static bool DeletesRestricted(CanvasActions actions) => !actions.AllowDeleteObject || !actions.AllowDeleteWire || actions.DeleteWireFilter is not null;

    private static IO<Unit> DeleteRestricted(Document document, CanvasActions restrictions)
        => document.Edit(("Delete", "Selection"), IO.lift(() => {
            ObjectList objects = document.Objects;
            Seq<(WireEnds Wire, Guid Source, Guid Target)> protectedWires = toSeq(objects.AllWires).Choose(wire =>
                from pair in WireGraph.Endpoints(document, wire)
                where !restrictions.AllowDeleteWire || restrictions.DeleteWireFilter?.Invoke(pair) is true
                select (wire, pair.Source.FoundingObject.InstanceId, pair.Target.FoundingObject.InstanceId)).Strict();
            HashSet<Guid> kept = toHashSet(protectedWires.Bind(static row => Seq(row.Source, row.Target)));
            Seq<Guid> removed = restrictions.AllowDeleteObject
                ? toSeq(objects.SelectedObjects).Map(static member => member.InstanceId).Filter(id => !kept.Contains(id)).Strict() : [];
            return Seq(DocumentEdit.Disconnect(toSeq(objects.SelectedWires.Except(protectedWires.Select(static row => row.Wire))).Strict()), DocumentEdit.Delete(removed));
        })).Map(unit);

    private static IO<Unit> Disabled(EditorMainMenu menu, CanvasActions actions) {
        Seq<MenuItem> barred = Seq<(MenuItem Item, bool Allowed)>(
                (menu.EditCut, !DeletesRestricted(actions)),
                (menu.EditPaste, actions.AllowMakeObject),
                (menu.EditPasteExotic, actions.AllowMakeObject),
                (menu.EditDelete, !DeletesRestricted(actions)),
                (menu.EditDeleteData, actions.AllowObjectResponse),
                (menu.EditSelectAll, actions.AllowObjectSelect),
                (menu.EditGroup, actions.AllowMakeObject),
                (menu.EditChain, actions.AllowMakeObject && !DeletesRestricted(actions)),
                (menu.EditCluster, actions.AllowMakeObject && !DeletesRestricted(actions)))
            .Filter(static gate => !gate.Allowed)
            .Map(static gate => gate.Item)
            .Strict();
        return barred.MapM(static item => Scopes.Changed(() => item.Shortcut, value => item.Shortcut = value, Keys.None)
                >> Scopes.Changed(() => item.Enabled, value => item.Enabled = value, value: false))
            .Bind(_ => HostEvent.Of<EventArgs>(handler => menu.Edit.Opening += handler, handler => menu.Edit.Opening -= handler).Within(_ => IO.lift(() => barred.Iter(static item => item.Enabled = false))));
    }
}
