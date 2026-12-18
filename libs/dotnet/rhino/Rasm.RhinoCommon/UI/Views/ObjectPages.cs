using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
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
        Seq<RhinoObject> Objects,
        Selection Selection,
        Option<RhinoViewport> Viewport) {
        internal bool SameTargets(PageContext other)
            => DocumentSerial == other.DocumentSerial
                && Objects.Map(static item => (item.Id, item.RuntimeSerialNumber)) == other.Objects.Map(static item => (item.Id, item.RuntimeSerialNumber))
                && Selection == other.Selection
                && Viewport.Map(static port => port.Id) == other.Viewport.Map(static port => port.Id);
    }

    private sealed record PageState(
        Option<PageContext> Context,
        bool Active,
        bool PendingEdit,
        bool PendingRefresh,
        bool ShouldRefresh,
        bool RefreshSelection);

    private readonly HostView.PropertiesPage _page;
    private readonly Atom<PageState> _state = Atom(new PageState(None, Active: false, PendingEdit: false, PendingRefresh: false, ShouldRefresh: false, RefreshSelection: false));
    private readonly CommitMode.Targets _targets;
    private readonly PageFrame _frame;

    internal DefinedPropertiesPage(HostView.PropertiesPage page) {
        _page = page;
        _targets = TargetsOf(() => _state.Value.Context);
        _frame = new PageFrame(() =>
            from scope in IO.lift(() => Scope(_state.Value.Context.Bind(Live).ValueUnsafe(), _targets))
            from mounted in HostedView.Opened(_page, scope)
            select _page.Subject is PageSubject.Objects
                ? mounted with { Listen = mounted.Listen >> Changes(mounted) }
                : mounted);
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
        ignore(_state.Swap(held => held with { Context = Some(snapshot), ShouldRefresh = false, RefreshSelection = false }));
        CommitMode.Targets eventTargets = TargetsOf(() => Some(snapshot));
        return Session.Run(IO.lift(() => _page.Subject switch {
            PageSubject.Objects => e.IncludesObjectsType(SupportedTypes, AllObjectsMustBeSupported),
            PageSubject.Viewport { ViewportTypes: var types } => snapshot.Viewport.Exists(port => types.Exists(held => held == port.ViewportType)),
        }).Bind(subject => subject ? Condition.Applies(_page.Visible, Scope(e.Document, eventTargets)) : IO.pure(value: false))).IfFail(alternative: false);
    }

    public override void UpdatePage(ObjectPropertiesPageEventArgs e)
        => IO.lift(() => Capture(e)).Bind(snapshot => _state.SwapIO(held => held.Active && !held.PendingEdit
                ? held with { Context = Some(snapshot), PendingRefresh = false, ShouldRefresh = true, RefreshSelection = false }
                : held with { Context = Some(snapshot), PendingRefresh = true, ShouldRefresh = false, RefreshSelection = false }))
            .Bind(Reread).Run();

    public override bool OnActivate(bool active)
        => (from next in _state.SwapIO(held => active
                ? held with { Active = true, PendingRefresh = false, ShouldRefresh = held.PendingRefresh && !held.PendingEdit && held.Context.IsSome, RefreshSelection = false }
                : held with { Active = false, ShouldRefresh = false, RefreshSelection = false })
            from activated in IO.lift(() => _frame.Activated(active))
            from reread in Reread(next)
            select activated).Run();

    public override void OnHelp() => ignore(Session.Run(HelpTopic.Shown(_page.Help)));

    public override Result RunScript(ObjectPropertiesPageEventArgs e) {
        PageContext snapshot = Capture(e);
        ignore(_state.Swap(held => held with { Context = Some(snapshot), ShouldRefresh = false, RefreshSelection = false }));
        return HostedView.Scripted(_page, Calls.Of(() => e.Document), TargetsOf(() => Some(snapshot)));
    }

    public void Dispose() => _frame.Dispose();

    // --- [MOUNTING]

    private RowScope Scope(RhinoDoc? document, CommitMode.Targets targets) => new(_page.Identity, Optional(document), targets);

    private static Option<RhinoDoc> Live(PageContext context)
        => context.DocumentSerial is 0 ? None : Optional(RhinoDoc.FromRuntimeSerialNumber(context.DocumentSerial));

    private IO<Unit> Reread(PageState state)
        => when(state.ShouldRefresh, IO.lift(_frame.Reread)).As();

    private PageContext Capture(ObjectPropertiesPageEventArgs e) {
        Seq<RhinoObject> objects = Conversions.Rows(e.Objects).Strict();
        (Seq<RhinoObject> grips, Seq<RhinoObject> items) = objects.Partition(static found => found is GripObject);
        Selection selection = new(
            items.Map(static found => (found.Id, State: ObjectSelection.Of(found))).Filter(static row => row.State.On).Strict(),
            SupportsSubObjects
                ? items.Bind(static found => Conversions.Rows(found.GetSelectedSubObjects()).Map(component => (found.Id, component))).Strict()
                : [],
            toSeq(grips.OfType<GripObject>()).Choose(GripReference.Of).Strict());
        return new(e.DocRuntimeSerialNumber, objects, selection, Optional(e.Viewport));
    }

    private CommitMode.Targets TargetsOf(Func<Option<PageContext>> read)
        => new(
            IO.lift(() => read().Match(Some: static held => held.Objects, None: static () => Seq<RhinoObject>())).OnMainThread,
            IO.lift(() => read().Bind(static held => held.Viewport)).OnMainThread) {
            Selected = IO.lift(() => read().Match(Some: static held => held.Selection, None: static () => Selection.Empty)).OnMainThread,
            Modify = edit => Calls.Captured<ObjectPropertiesPageEventArgs, Unit>(
                callback => ModifyPage(args => callback(args)),
                args => (_state.SwapIO(static held => held with { PendingEdit = true, ShouldRefresh = false, RefreshSelection = false }) >> edit.Ensuring(
                    IO.lift(() => Capture(args)).Bind(after => _state.SwapIO(held => held with {
                                Context = Some(after),
                                PendingEdit = false,
                                PendingRefresh = false,
                                ShouldRefresh = held.Active,
                                RefreshSelection = false,
                            })).Bind(Reread))).OnMainThread,
        };

    private IO<Unit> Changes(Mounted mounted)
        => (DocumentEvents.AttributesChanged.Choose(static args => Some((Document: args.DocumentSerialNumber, Id: Some(args.RhinoObject.Id), Selection: false)))
            + DocumentEvents.ObjectReplacing.Choose(static args => Some((Document: args.DocumentSerialNumber, Id: Some(args.ObjectId), Selection: false)))
            + DocumentEvents.SelectionChanged.Choose(static args => Some((Document: args.DocumentSerial, Id: Option<Guid>.None, Selection: true))))
            .PerTurn()
            .Within(changed => _state.SwapIO(held => held.Context.Match(
                Some: current => {
                    Seq<(uint Document, Option<Guid> Id, bool Selection)> relevant = changed.Filter(row => row.Document == current.DocumentSerial).Strict();
                    bool selectionChanged = relevant.Exists(static row => row.Selection);
                    HashSet<Guid> ids = toHashSet(relevant.Choose(static row => row.Id));
                    bool targetChanged = !ids.IsEmpty && current.Objects.Exists(target => ids.Contains(target.Id));
                    return !selectionChanged && !targetChanged
                        ? held with { ShouldRefresh = false, RefreshSelection = false }
                        : held.Active && !held.PendingEdit
                            ? held with { PendingRefresh = false, ShouldRefresh = true, RefreshSelection = selectionChanged }
                            : held with { PendingRefresh = true, ShouldRefresh = false, RefreshSelection = false };
                },
                None: () => held with { ShouldRefresh = false, RefreshSelection = false })).Bind(next => !next.ShouldRefresh
                ? unitIO
                : next.RefreshSelection
                    ? next.Context.Bind(current => Live(current).Map(doc => Refreshed(current, doc, mounted))).IfNone(unitIO)
                    : mounted.Reread).OnMainThread, Delivery.Posted);

    private IO<Unit> Refreshed(PageContext current, RhinoDoc doc, Mounted mounted)
        => Selection.Read(doc).Map(live => {
            Seq<RhinoObject> objects = Conversions.Rows(GetSelectedObjects(SupportedTypes)).Strict();
            (Seq<RhinoObject> grips, Seq<RhinoObject> items) = objects.Partition(static found => found is GripObject);
            HashSet<Guid> allowed = toHashSet(items.Map(static item => item.Id));
            return current with {
                Objects = objects,
                Selection = new(
                    live.Objects.Filter(row => allowed.Contains(row.Id)).Strict(),
                    SupportsSubObjects ? live.SubObjects.Filter(row => allowed.Contains(row.ObjectId)).Strict() : [],
                    toSeq(grips.OfType<GripObject>()).Choose(GripReference.Of).Strict()),
            };
        }).Bind(refreshed => when(!current.SameTargets(refreshed),
            _state.SwapIO(held => held.Context.Exists(snapshot => ReferenceEquals(snapshot, current)) && held.Active && !held.PendingEdit
                ? held with { Context = Some(refreshed), PendingRefresh = false, ShouldRefresh = false, RefreshSelection = false }
                : held)
                .Bind(next => when(next.Context.Exists(snapshot => ReferenceEquals(snapshot, refreshed)), mounted.Reread).As())).As());
}
