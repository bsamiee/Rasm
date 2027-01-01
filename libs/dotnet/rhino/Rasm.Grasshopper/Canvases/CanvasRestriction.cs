using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Events;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Canvases;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CanvasRestriction {
    private static readonly ConditionalWeakTable<Canvas, HostEvent<KeyEventArgs>> s_keys = [];

    internal static IO<Unit> Of(Canvas canvas, Seq<Expression<Func<CanvasActions, bool>>> denied,
        Option<(Func<IParameter, IParameter, bool> Make, Func<IParameter, IParameter, bool> Keep)> filters = default)
        => from actions in IO.lift(static () => new CanvasActions())
           let live = canvas.AllowedActions
           from barred in denied.IterM(permission => Scopes.Changed(actions, permission, static _ => false)
               >> Scopes.Changed(live, permission, static _ => false))
           from filtered in filters.Traverse(pair =>
               Scopes.Changed(live, static held => held.MakeWireFilter, prior =>
                   wire => Session.Run(IO.lift(() => prior?.Invoke(wire) is not false && pair.Make(wire.source, wire.target))).IfFail(alternative: false))
               >> Scopes.Changed(live, static held => held.DeleteWireFilter, prior =>
                   wire => Session.Run(IO.lift(() => prior?.Invoke(wire) is true || pair.Keep(wire.source, wire.target))).IfFail(alternative: true))).As()
           from objects in unless(actions.AllowObjectSelect, Scopes.Changed(canvas, static held => held.WindowSelectObjects, static _ => false)
               >> Scopes.Changed(canvas, static held => held.WindowSelectGroups, static _ => false)).As()
           from wires in unless(actions.AllowObjectSelect && actions.AlloWireSelect,
               Scopes.Changed(canvas, static held => held.WindowSelectWires, static _ => false)).As()
           from dragging in unless(actions.AllowDrag, canvas.InDocument(document => Scopes.Changed(document, static held => held.ViewportDragging, static _ => false,
               (held, value) => _ = ReferenceEquals(held, canvas.Document) ? canvas.ViewportDragging = value : held.ViewportDragging = value))).As()
           let restrictDelete = filters.IsSome || !actions.AllowDeleteObject || !actions.AllowDeleteWire
           from focused in when(restrictDelete || !actions.AlloWireSelect || !actions.AllowObjectResponse,
               s_keys.GetValue(canvas, static host => new HostEvent<KeyEventArgs>(nameof(Canvas.KeyDown), notify => Guarded(host, notify)).Shared())
                   .Subscribe(args => ignore(TryDelete(canvas, args)))).As()
           from menu in Optional(Editor.Instance).Filter(editor => ReferenceEquals(editor.Canvas, canvas))
               .Map(editor => IO.lift(Conversions.Cast<EditorMainMenu>(editor.Menu)).Bind(host => Disabled(host, canvas, actions, restrictDelete))).IfNone(unitIO)
           select unit;

    internal static bool TryDelete(Canvas canvas, KeyEventArgs args) {
        CanvasActions actions = canvas.AllowedActions;
        if (args.Handled || args.Key is not (Keys.Delete or Keys.Backspace)
            || (actions.AllowDeleteObject && actions.AllowDeleteWire && actions.DeleteWireFilter is null)) return false;
        args.Handled = true;
        return Delete(canvas, args.KeyData).Return(anything: true);
    }

    private static IO<Unit> Guarded(Canvas canvas, Action<KeyEventArgs> notify) {
        ResponseHooks guard = new();
        IResponsive? target = null;
        guard.KeyDownHook += args => {
            notify(args);
            return args.Handled ? Response.Handled : Response.Ignored;
        };
        guard.MouseDownHook += args => args.Buttons is MouseButtons.Primary
            && ((canvas.CursorMode is CursorMode.EditActive && !canvas.AllowedActions.AllowObjectResponse)
                || (!canvas.AllowedActions.AlloWireSelect && canvas.ResolvePick(args.ContentLocation, includeGrips: false, includeForeground: true, includeBackground: true, includeWires: true, recursive: true).Kind is Pick.Wire))
            ? Response.Handled
            : Response.Ignored;
        return Scopes.Acquired(IO.lift(() => canvas.PushFocus(guard)), _ => IO.lift(() => canvas.PopFocus(guard)).OnMainThread)
            >> Scopes.Released(IO.lift(() => Hover(args: null)).OnMainThread)
            >> HostEvent.Of<MouseEventArgs>(handler => canvas.MouseLeave += handler, handler => canvas.MouseLeave -= handler).Subscribe(_ => Hover(args: null))
            >> HostEvent.Of<MouseEventArgs>(handler => canvas.MouseMove += handler, handler => canvas.MouseMove -= handler).Subscribe(Hover);

        void Hover(MouseEventArgs? args) {
            IResponsive? next = args is { Buttons: MouseButtons.None } && ReferenceEquals(canvas.FocusObject, guard) ? canvas.FindOverTarget(args.Location) : null;
            IResponsive? prior = Interlocked.Exchange(ref target, next);
            if (!ReferenceEquals(prior, next)) prior?.Responder.MouseLeave();
            if (args is not null) next?.Responder.MouseOver(new ResponseMouseArgs(canvas, args));
        }
    }

    private static Unit Delete(Canvas canvas, Keys shortcut) {
        Document? document = canvas.Document;
        return CanvasOperations.Forwarded(canvas, shortcut) || document is null || !ReferenceEquals(document, canvas.Document)
                ? unit : ignore(Session.Run(document.Edit(("Delete", "Selection"), IO.lift(() => Deletions(document, canvas.AllowedActions)))));
    }

    private static Seq<DocumentEdit> Deletions(Document document, CanvasActions actions) {
        ObjectList objects = document.Objects;
        Seq<(WireEnds Wire, Guid Source, Guid Target)> protectedWires = actions.AllowDeleteWire && actions.DeleteWireFilter is null ? [] : toSeq(objects.AllWires).Choose(wire =>
            from pair in WireGraph.Endpoints(document, wire)
            where !actions.AllowDeleteWire || actions.DeleteWireFilter?.Invoke(pair) is true
            select (wire, pair.Source.FoundingObject.InstanceId, pair.Target.FoundingObject.InstanceId)).Strict();
        HashSet<Guid> kept = toHashSet(protectedWires.Bind(static row => Seq(row.Source, row.Target)));
        Seq<Guid> removed = actions.AllowDeleteObject
            ? toSeq(objects.SelectedObjects).Map(static member => member.InstanceId).Filter(id => !kept.Contains(id)).Strict() : [];
        Seq<WireEnds> disconnected = actions.AllowDeleteWire ? toSeq(objects.SelectedWires.Except(protectedWires.Select(static row => row.Wire))).Strict() : [];
        return Seq(DocumentEdit.Disconnect(disconnected), DocumentEdit.Delete(removed));
    }

    private static IO<Unit> Disabled(EditorMainMenu menu, Canvas canvas, CanvasActions actions, bool restrictDelete) {
        static Seq<MenuItem> Denied(bool allowed, params Seq<MenuItem> items) => allowed ? [] : items;
        Seq<MenuItem> barred = Denied(!restrictDelete, menu.EditCut)
            + Denied(actions.AllowMakeObject, menu.EditPaste, menu.EditPasteExotic, menu.EditGroup)
            + Denied(actions.AllowObjectResponse, menu.EditDeleteData)
            + Denied(actions.AllowObjectSelect, menu.EditSelectAll, menu.EditInvertSelection, menu.EditSelectObjects, menu.EditSelectGroups)
            + Denied(actions.AllowObjectSelect && actions.AlloWireSelect, menu.EditSelectWires)
            + Denied(actions.AllowMakeObject && !restrictDelete, menu.EditChain, menu.EditCluster);
        return when(restrictDelete, Scopes.Changed(menu.EditDelete, static item => item.Command,
                _ => new Command((_, _) => Delete(canvas, menu.EditDelete.Shortcut)))).As()
            >> barred.IterM(static item => Scopes.Changed(item, static held => held.Shortcut, static _ => Keys.None)
                >> Scopes.Changed(item, static held => held.Enabled, static _ => false))
            >> HostEvent.Of<EventArgs>(handler => menu.Edit.Opening += handler, handler => menu.Edit.Opening -= handler)
                .Within(_ => IO.lift(() => barred.Iter(static item => item.Enabled = false)));
    }
}
