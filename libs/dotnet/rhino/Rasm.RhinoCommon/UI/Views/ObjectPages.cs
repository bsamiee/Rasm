using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Views;

// --- [MODELS] --------------------------------------------------------------------------

public closed record PageSubject {
    public sealed record Objects : PageSubject {
        public Option<ObjectType> SupportedTypes { get; init; }
        public Option<bool> AllObjectsMustBeSupported { get; init; }
        public Option<bool> SupportsSubObjects { get; init; }
        public Option<PropertyPageType> PageType { get; init; }
    }

    public sealed record Viewport(Seq<ViewportType> ViewportTypes) : PageSubject;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal sealed class DefinedPropertiesPage : ObjectPropertiesPage, IDisposable {
    private sealed record PageContext(
        uint DocumentSerial,
        uint EventSerial,
        Seq<RhinoObject> Objects,
        Selection Selection,
        Option<RhinoViewport> Viewport) {
        internal Option<RhinoDoc> LiveDocument => DocumentSerial == 0 ? None : Optional(RhinoDoc.FromRuntimeSerialNumber(DocumentSerial));

        internal bool SameTargets(PageContext other)
            => DocumentSerial == other.DocumentSerial
                && Objects.Map(static item => (item.Id, item.RuntimeSerialNumber)) == other.Objects.Map(static item => (item.Id, item.RuntimeSerialNumber))
                && Selection == other.Selection
                && Viewport.Map(static port => port.Id) == other.Viewport.Map(static port => port.Id);
    }

    private sealed record PageState(Option<PageContext> Context, bool Active, bool PendingEdit, bool PendingRefresh);

    private readonly HostView.PropertiesPage _page;
    private readonly Atom<PageState> _state = Atom(new PageState(None, Active: false, PendingEdit: false, PendingRefresh: false));
    private readonly CommitMode.Targets _targets;
    private readonly PageFrame _frame;

    internal DefinedPropertiesPage(HostView.PropertiesPage page) {
        _page = page;
        _targets = TargetsOf(() => _state.Value.Context);
        _frame = new PageFrame(() =>
            from scope in IO.lift(() => Scope(_state.Value.Context.Bind(static held => held.LiveDocument).ValueUnsafe(), _targets))
            from mounted in HostedView.Opened(_page, scope)
            select _page.Subject is PageSubject.Objects
                ? mounted with { Listen = mounted.Listen >> Changes(mounted) >> TrackEdits(mounted) }
                : mounted with { Listen = mounted.Listen >> TrackEdits(mounted) });
    }

    // --- [PAGE]

    public override string EnglishPageTitle => _page.Presentation.Name;

    public override string LocalPageTitle => _page.Title.Local;

    public override PropertyPageType PageType
        => _page.Subject switch {
            PageSubject.Objects { PageType: var declared } => declared.IfNone(() => base.PageType),
            PageSubject.Viewport => PropertyPageType.View,
        };

    public override ObjectType SupportedTypes => Objects.Bind(static held => held.SupportedTypes).IfNone(() => base.SupportedTypes);

    public override bool AllObjectsMustBeSupported => Objects.Bind(static held => held.AllObjectsMustBeSupported).IfNone(() => base.AllObjectsMustBeSupported);

    public override bool SupportsSubObjects => Objects.Bind(static held => held.SupportsSubObjects).IfNone(() => base.SupportsSubObjects);

    public override int Index => _page.Index.IfNone(() => base.Index);

    public override System.Drawing.Icon? PageIcon(System.Drawing.Size sizeInPixels)
        => Session.Run(_page.Presentation.Icon.Traverse(icon => Icons.DrawingIcon(icon, sizeInPixels)).As()).ToOption().Flatten().ValueUnsafe();

    public override HostFrame PageControl => _frame.Control;

    private Option<PageSubject.Objects> Objects
        => _page.Subject switch {
            PageSubject.Objects held => Some(held),
            PageSubject.Viewport => None,
        };

    // --- [CALLBACKS]

    public override bool ShouldDisplay(ObjectPropertiesPageEventArgs e) {
        PageContext snapshot = Capture(e);
        ignore(_state.Swap(held => held with { Context = Some(snapshot) }));
        CommitMode.Targets eventTargets = TargetsOf(() => Some(snapshot));
        return Session.Run(IO.lift(() => _page.Subject switch {
            PageSubject.Objects => e.IncludesObjectsType(SupportedTypes, AllObjectsMustBeSupported),
            PageSubject.Viewport { ViewportTypes: var types } => snapshot.Viewport.Exists(port => types.Exists(held => held == port.ViewportType)),
        }).Bind(subject => subject ? Condition.Applies(_page.Visible, Scope(e.Document, eventTargets)) : IO.pure(value: false))).IfFail(alternative: false);
    }

    public override void UpdatePage(ObjectPropertiesPageEventArgs e) {
        PageContext snapshot = Capture(e);
        PageState next = _state.Swap(held => held.Active && !held.PendingEdit
            ? held with { Context = Some(snapshot), PendingRefresh = false }
            : held with { Context = Some(snapshot), PendingRefresh = true });
        if (next.Active && !next.PendingEdit)
            _frame.Reread();
    }

    public override bool OnActivate(bool active) {
        bool refresh = _state.Swap(held => active
            ? held with { Active = true, PendingRefresh = false }
            : held with { Active = false }).Active && active;
        bool activated = _frame.Activated(active);
        if (refresh && _state.Value.Context.IsSome)
            _frame.Reread();
        return activated;
    }

    public override void OnHelp() => ignore(Session.Run(HelpTopic.Shown(_page.Help)));

    public override Result RunScript(ObjectPropertiesPageEventArgs e) {
        PageContext snapshot = Capture(e);
        ignore(_state.Swap(held => held with { Context = Some(snapshot) }));
        return HostedView.Scripted(_page, Calls.Of(() => e.Document), TargetsOf(() => Some(snapshot)));
    }

    internal IO<Unit> Modify(Func<ObjectPropertiesPageEventArgs, IO<Unit>> edit)
        => Calls.Captured<ObjectPropertiesPageEventArgs, Unit>(
            callback => ModifyPage(args => callback(args)),
            args => from entered in _state.SwapIO(static held => held with { PendingEdit = true })
                    from applied in edit(args).Ensuring(IO.lift(() => {
                        PageContext after = Capture(args);
                        PageState next = _state.Swap(held => held with { Context = Some(after), PendingEdit = false, PendingRefresh = false });
                        if (next.Active)
                            _frame.Reread();
                    }))
                    select applied).OnMainThread;

    public void Dispose() => _frame.Dispose();

    // --- [MOUNTING]

    private RowScope Scope(RhinoDoc? document, CommitMode.Targets targets) => new(_page.Identity, Optional(document), targets);

    private PageContext Capture(ObjectPropertiesPageEventArgs e) {
        Seq<RhinoObject> objects = Conversions.Rows(e.Objects).Strict();
        Selection selection = SelectionOf(objects);
        return new(e.DocRuntimeSerialNumber, e.EventRuntimeSerialNumber, objects, selection, Optional(e.Viewport));
    }

    private Selection SelectionOf(Seq<RhinoObject> objects) {
        (Seq<RhinoObject> grips, Seq<RhinoObject> items) = objects.Partition(static found => found is GripObject);
        return new Selection(
            items.Map(static found => (found.Id, State: ObjectSelection.Of(found))).Filter(static row => row.State.On).Strict(),
            SupportsSubObjects
                ? items.Bind(static found => Conversions.Rows(found.GetSelectedSubObjects()).Map(component => (found.Id, component))).Strict()
                : [],
            toSeq(grips.OfType<GripObject>()).Choose(GripReference.Of).Strict());
    }

    private static CommitMode.Targets TargetsOf(Func<Option<PageContext>> read)
        => new(
            IO.lift(() => read().Match(Some: static held => held.Objects, None: static () => Seq<RhinoObject>())).OnMainThread,
            IO.lift(() => read().Bind(static held => held.Viewport)).OnMainThread) {
            Selection = IO.lift(() => read().Match(Some: static held => held.Selection, None: static () => Selection.Empty)).OnMainThread,
        };

    private IO<Unit> TrackEdits(Mounted mounted)
        => mounted.Edited.Within(_ => _state.SwapIO(static held => held with { PendingEdit = false }).Map(unit));

    private IO<Unit> Changes(Mounted mounted)
        => (DocumentEvents.AttributesChanged.Choose(static args => Some((Document: args.DocumentSerialNumber, Id: Some(args.RhinoObject.Id), Selection: false)))
            + DocumentEvents.ObjectReplacing.Choose(static args => Some((Document: args.DocumentSerialNumber, Id: Some(args.ObjectId), Selection: false)))
            + DocumentEvents.SelectionChanged.Choose(static args => Some((Document: args.DocumentSerial, Id: Option<Guid>.None, Selection: true))))
            .PerTurn()
            .Within(changed => RefreshFor(changed, mounted), Delivery.Posted);

    private IO<Unit> RefreshFor(Seq<(uint Document, Option<Guid> Id, bool Selection)> changed, Mounted mounted)
        => IO.lift(() => _state.Value).Bind(state => state.Context.Match(
            None: static () => unitIO,
            Some: current => {
                Seq<(uint Document, Option<Guid> Id, bool Selection)> relevant = changed.Filter(row => row.Document == current.DocumentSerial).Strict();
                if (relevant.IsEmpty)
                    return unitIO;
                bool selectionChanged = relevant.Exists(static row => row.Selection);
                HashSet<Guid> ids = toHashSet(relevant.Choose(static row => row.Id));
                bool targetChanged = !ids.IsEmpty && current.Objects.Exists(target => ids.Contains(target.Id));
                if (!selectionChanged && !targetChanged)
                    return unitIO;
                if (state.PendingEdit)
                    return _state.SwapIO(static held => held with { PendingRefresh = true }).Map(unit);
                if (!state.Active)
                    return _state.SwapIO(static held => held with { PendingRefresh = true }).Map(unit);
                return selectionChanged
                    ? RefreshSelection(current, mounted)
                    : mounted.Reread;
            })).OnMainThread;

    private IO<Unit> RefreshSelection(PageContext current, Mounted mounted)
        => current.LiveDocument.Match(
            None: static () => unitIO,
            Some: doc => Selection.Read(doc).Bind(live => {
                HashSet<Guid> selectedIds = toHashSet(live.Objects.Map(static row => row.Id)
                    + (SupportsSubObjects ? live.SubObjects.Map(static row => row.ObjectId) : [])
                    + live.Grips.Map(static row => row.OwnerId));
                Seq<RhinoObject> objects = toSeq(selectedIds).Choose(id => Optional(doc.Objects.FindId(id))).Strict();
                PageContext refreshed = current with {
                    Objects = objects,
                    Selection = SupportsSubObjects ? live : live with { SubObjects = [] },
                };
                return current.SameTargets(refreshed)
                    ? unitIO
                    : _state.SwapIO(held => held with { Context = Some(refreshed), PendingRefresh = false }) >> mounted.Reread;
            }));
}
