using Eto.Forms;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns.HostViews;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class DefinedOptionsPage : OptionsDialogPage, IDisposable {
    private readonly HostView.Page _page;
    private readonly Option<RhinoDoc> _document;
    private readonly Settlements _held = new();
    private HostFrame? _control;

    internal DefinedOptionsPage(HostView.Page page, Option<RhinoDoc> document) : base(page.Presentation.Name) {
        (_page, _document) = (page, document);
        (NavigationTextIsBold, NavigationTextColor) = (page.NavigationBold, Conversions.Unset(page.NavigationColor));
    }

    // --- [PAGE]

    public override string LocalPageTitle => _page.Title.Local;

    public override System.Drawing.Image? PageImage
        => Session.Run(IconSlot.Page.Square.Bind(pixels => _page.Presentation.Icon.Match(
                Some: icon => Icons.Raster(icon, pixels).Map(static System.Drawing.Image? (bitmap) => bitmap),
                None: () => IO.lift(() => Session.PlugIn.Map(plugIn => (System.Drawing.Image?)plugIn.Icon(pixels))))))
            .IfFail((System.Drawing.Image?)null);

    public override HostFrame PageControl
        => _control ??= new(() => Mounting(new RowScope(_page.Identity, _document) { Mode = _page.Commit, Held = _held }).Bind(static mounted => mounted.Styled));

    public override bool ShowApplyButton => _page.Commit is CommitMode.Deferred;

    public override bool ShowDefaultsButton => true;

    // --- [CALLBACKS]

    public override bool OnActivate(bool active) => Session.Run(PageControl.Hosted.Showing(active)).IsSucc;

    public override void OnHelp() => ignore(Session.Run(_page.ShowHelp));

    public override bool OnApply() => Session.Run(Settled(_held.Accept)).IsSucc;

    public override void OnCancel() => ignore(Session.Run(Settled(_held.Discard)));

    public override void OnDefaults() => ignore(PageControl.Hosted.Run(static mounted => mounted.Reset));

    public override Result RunScript(RhinoDoc doc, RunMode mode) => HostedView.Scripted(_page, new RowScope(_page.Identity, Some(doc)));

    // --- [MOUNTING]

    private IO<Unit> Settled(IO<Unit> settle) => settle >> IO.lift(() => { Modified = false; });

    private IO<Mounted> Mounting(RowScope scope)
        => from mounted in _page.Open(scope)
           from discarded in Scopes.Released(_held.Discard.OnMainThread)
           from closed in OperatingSystem.IsMacOS()
               ? HostedView.Loaded(PageControl, WindowClosed)
               : unitIO
           select mounted with {
               Listen = mounted.Listen
                   >> mounted.Edited.Within(_ => IO.lift(() => { Modified = true; }))
                   >> _page.Visible.Traverse(rule => rule.Changed(scope).Within(_ =>
                       rule.Holds(scope).Bind(shown => unless(shown, IO.lift(RemovePage)).As()))).As().Map(static _ => unit),
           };

    private IO<Unit> WindowClosed
        => IO.lift(() => Optional(_page.Kind switch {
            OptionsDialogPage.PageType.Options => RhinoEtoApp.ApplicationPreferencesWindowForPage(this),
            OptionsDialogPage.PageType.DocumentProperties => RhinoEtoApp.DocumentPropertiesWindowForPage(this),
        }))
            .Bind(window => window.Traverse(held =>
                HostEvent.Of<EventArgs>(h => held.Closed += h, h => held.Closed -= h).Within(_ => Settled(_held.Discard))).As())
            .Map(static _ => unit);

    // --- [CLEANUP]

    public void Dispose() => _control?.Dispose();
}

internal sealed class DefinedPropertiesPage : ObjectPropertiesPage, IDisposable {
    private sealed record PageContext(uint Serial, Seq<RhinoObject> Objects, SelectionSet Selection, Option<RhinoViewport> Viewport) {
        internal Option<RhinoDoc> Document => Optional(RhinoDoc.FromRuntimeSerialNumber(Serial));

        internal Seq<(Guid Id, uint Revision)> Targets { get; } = Objects.Map(static item => (item.Id, item.RuntimeSerialNumber)).Strict();
    }

    private readonly HostView.PropertiesPage _page;
    private Option<PageContext> _context;
    private HostFrame? _control;
    private bool _editing;

    internal DefinedPropertiesPage(HostView.PropertiesPage page) => _page = page;

    // --- [PAGE]

    public override string EnglishPageTitle => _page.Presentation.Name;

    public override string LocalPageTitle => _page.Title.Local;

    public override PropertyPageType PageType => _page.PageType;

    public override ObjectType SupportedTypes => _page.SupportedTypes;

    public override bool AllObjectsMustBeSupported => _page.AllObjectsMustBeSupported;

    public override bool SupportsSubObjects => _page.SupportsSubObjects;

    public override int Index => _page.Index;

    public override System.Drawing.Icon? PageIcon(System.Drawing.Size sizeInPixels)
        => Session.Run(_page.Presentation.Icon.Traverse(icon => Icons.DrawingIcon(icon, sizeInPixels)).As()).ToOption().Flatten().ValueUnsafe();

    public override HostFrame PageControl
        => _control ??= new(() => _page.Open(Scope(IO.lift(() => _context)))
            .Bind(mounted => (PageType is PropertyPageType.View ? mounted : mounted with { Listen = mounted.Listen >> Changes }).Styled));

    // --- [CALLBACKS]

    public override bool ShouldDisplay(ObjectPropertiesPageEventArgs e) {
        PageContext current = Capture(e);
        _context = Some(current);
        return Session.Run(IO.lift(() => PageType is PropertyPageType.View
            ? current.Viewport.Exists(port => _page.ViewportTypes.IsEmpty || _page.ViewportTypes.Exists(type => type == port.ViewportType))
            : e.IncludesObjectsType(SupportedTypes, AllObjectsMustBeSupported)).Bind(matches => matches ? Condition.Applies(_page.Visible, Scope(IO.pure(Some(current)))) : IO.pure(value: false))).IfFail(alternative: false);
    }

    public override void UpdatePage(ObjectPropertiesPageEventArgs e) => Refresh(Capture(e));

    public override bool OnActivate(bool active) => Session.Run(PageControl.Hosted.Showing(active)).IsSucc;

    public override void OnHelp() => ignore(Session.Run(_page.ShowHelp));

    public override Result RunScript(ObjectPropertiesPageEventArgs e) => HostedView.Scripted(_page, Scope(IO.pure(Some(Capture(e)))) with { Document = Optional(e.Document) });

    // --- [TARGETS]

    private PageContext Capture(ObjectPropertiesPageEventArgs e) {
        Seq<RhinoObject> rows = Conversions.Rows(e.Objects).Strict();
        return new(e.DocRuntimeSerialNumber, rows, SelectionSet.Of(rows, SupportsSubObjects), Optional(e.Viewport));
    }

    private RowScope Scope(IO<Option<PageContext>> read)
        => new(_page.Identity, _context.Bind(static held => held.Document)) {
            Objects = read.Map(static current => current.Map(static held => held.Objects).IfNone([])).OnMainThread,
            Viewport = read.Map(static current => current.Bind(static held => held.Viewport)).OnMainThread,
            Selected = read.Map(static current => current.Map(static held => held.Selection).IfNone(SelectionSet.Empty)).OnMainThread,
            Modify = edit => Calls.Answered<ObjectPropertiesPageEventArgs, Unit>(callback => ModifyPage(args => callback(args)),
                args => (Scopes.Changed(() => _editing, active => _editing = active, value: true) >> edit).Bracket()
                    .Ensuring(IO.lift(() => UpdatePage(args)))).OnMainThread,
        };

    private void Refresh(PageContext current) {
        _context = Some(current);
        ignore(Optional(_control).Filter(_ => !_editing).Iter(static frame => frame.Hosted.Reread()));
    }

    private IO<Unit> Changes
        => (DocumentEvents.AttributesChanged.Choose(static args => Some((Serial: args.DocumentSerialNumber, Id: Some(args.RhinoObject.Id))))
            + DocumentEvents.ObjectReplacing.Choose(static args => Some((Serial: args.DocumentSerialNumber, Id: Some(args.ObjectId))))
            + DocumentEvents.SelectionChanged.Choose(static args => Some((Serial: args.DocumentSerialNumber, Id: Option<Guid>.None))))
            .PerTurn().Within(changes => IO.lift(() => _context.Filter(_ => !_editing).Iter(current => {
                Seq<Option<Guid>> updated = changes.Filter(change => change.Serial == current.Serial).Map(static change => change.Id).Strict();
                HashSet<Guid> ids = toHashSet(updated.Somes());
                bool changed = current.Targets.Exists(target => ids.Contains(target.Id));
                current.Document.Filter(_ => changed || updated.Exists(static id => id.IsNone))
                    .Map(_ => Capture(new ObjectPropertiesPageEventArgs(this)))
                    .Filter(next => changed || current.Targets != next.Targets || current.Selection != next.Selection)
                    .Iter(Refresh);
            })).OnMainThread, Delivery.Posted);

    // --- [CLEANUP]

    public void Dispose() {
        _context = None;
        _control?.Dispose();
    }
}
