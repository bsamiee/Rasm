using Eto.Forms;
using Rasm.Editing;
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

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<OptionsDialogPage.PageType>(SkipIComparable = true, SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class PageDialog {
    public static readonly PageDialog Options = new(OptionsDialogPage.PageType.Options, "OptionsPage", RhinoEtoApp.ApplicationPreferencesWindowForPage);
    public static readonly PageDialog DocumentProperties = new(
        OptionsDialogPage.PageType.DocumentProperties, "DocumentPropertiesPage", RhinoEtoApp.DocumentPropertiesWindowForPage);

    private string Command { get; }

    [UseDelegateFromConstructor]
    public partial Window? WindowForPage(OptionsDialogPage page);

    public IO<Unit> Open(RhinoDoc doc, string englishTitle)
        => IO.lift(() => ScriptWord.Validated(englishTitle)).Bind(word => new Macro(Command, [word]).Run(doc));
}

internal sealed class DefinedOptionsPage : OptionsDialogPage, IDisposable {
    private readonly HostView.Page _page;
    private readonly Settlements _held = new();
    private readonly CommitMode _mode;
    private readonly PageFrame _frame;

    internal DefinedOptionsPage(HostView.Page page, Option<RhinoDoc> document) : base(page.Presentation.Name) {
        (_page, _mode) = (page, page.Commit(_held));
        _frame = new PageFrame(() => Mounting(new RowScope(page.Identity, document, _mode)));
        (NavigationTextIsBold, NavigationTextColor) = (page.NavigationBold, Conversions.Unset(page.NavigationColor));
    }

    // --- [PAGE]

    public override string LocalPageTitle => _page.Title.Local;

    public override System.Drawing.Image? PageImage
        => Session.Run(IconSlot.Page.Square.Bind(pixels => _page.Presentation.Icon.Match(
                Some: icon => Icons.Raster(icon, pixels).Map(static System.Drawing.Image? (bitmap) => bitmap),
                None: () => IO.lift(() => Session.PlugIn.Map(plugIn => (System.Drawing.Image?)plugIn.Icon(pixels))))))
            .IfFail((System.Drawing.Image?)null);

    public override HostFrame PageControl => _frame.Control;

    public override bool ShowApplyButton => _mode is CommitMode.Deferred;

    public override bool ShowDefaultsButton => true;

    // --- [CALLBACKS]

    public override bool OnActivate(bool active) => _frame.Activated(active);

    public override void OnHelp() => ignore(Session.Run(_page.ShowHelp));

    public override bool OnApply() => Session.Run(Settled(_held.Accept)).IsSucc;

    public override void OnCancel() => ignore(Session.Run(Settled(_held.Discard)));

    public override void OnDefaults() => ignore(_frame.Run(static mounted => mounted.Reset));

    public override Result RunScript(RhinoDoc doc, RunMode mode) => HostedView.Scripted(_page, IO.pure(doc), new CommitMode.Immediate());

    // --- [MOUNTING]

    private IO<Unit> Settled(IO<Unit> settle) => settle >> IO.lift(() => { Modified = false; });

    private IO<Mounted> Mounting(RowScope scope)
        => from mounted in _page.Open(scope)
           from discarded in Scopes.Released(_held.Discard.OnMainThread)
           from closed in OperatingSystem.IsMacOS()
               ? HostedView.Loaded(_frame.Control, WindowClosed)
               : unitIO
           select mounted with {
               Listen = mounted.Listen
                   >> mounted.Edited.Within(_ => IO.lift(() => { Modified = true; }))
                   >> _page.Visible.Traverse(rule => rule.Changed(scope).Within(_ =>
                       rule.Holds(scope).Bind(shown => unless(shown, IO.lift(RemovePage)).As()))).As().Map(static _ => unit),
           };

    private IO<Unit> WindowClosed
        => IO.lift(() => Optional(_page.Kind.WindowForPage(this)))
            .Bind(window => window.Traverse(held =>
                HostEvent.Of<EventArgs>(h => held.Closed += h, h => held.Closed -= h).Within(_ => Settled(_held.Discard))).As())
            .Map(static _ => unit);

    // --- [CLEANUP]

    public void Dispose() => _frame.Dispose();
}

public closed record PageSubject {
    public sealed record Objects : PageSubject {
        public Option<ObjectType> SupportedTypes { get; init; }
        public Option<bool> AllObjectsMustBeSupported { get; init; }
        public Option<bool> SupportsSubObjects { get; init; }
        public Option<PropertyPageType> PageType { get; init; }
    }

    public sealed record Viewport(Seq<ViewportType> ViewportTypes) : PageSubject;
}

internal sealed class DefinedPropertiesPage : ObjectPropertiesPage, IDisposable {
    private sealed record PageContext(uint Serial, Seq<RhinoObject> Objects, Selection Selection, Option<RhinoViewport> Viewport) {
        internal Option<RhinoDoc> Document => Optional(RhinoDoc.FromRuntimeSerialNumber(Serial));

        internal Seq<(Guid Id, uint Revision)> Targets { get; } = Objects.Map(static item => (item.Id, item.RuntimeSerialNumber)).Strict();
    }

    private readonly HostView.PropertiesPage _page;
    private readonly PageFrame _frame;
    private Option<PageContext> _context;
    private bool _editing;

    internal DefinedPropertiesPage(HostView.PropertiesPage page) {
        _page = page;
        _frame = new PageFrame(() => page.Open(Scope(IO.lift(() => _context)))
            .Map(mounted => page.Subject is PageSubject.Objects ? mounted with { Listen = mounted.Listen >> Changes } : mounted));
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
        PageContext current = Capture(e);
        _context = Some(current);
        return Session.Run(IO.lift(() => _page.Subject switch {
            PageSubject.Objects => e.IncludesObjectsType(SupportedTypes, AllObjectsMustBeSupported),
            PageSubject.Viewport { ViewportTypes: var types } => current.Viewport.Exists(port => types.Exists(type => type == port.ViewportType)),
        }).Bind(matches => matches ? Condition.Applies(_page.Visible, Scope(IO.pure(Some(current)))) : IO.pure(value: false))).IfFail(alternative: false);
    }

    public override void UpdatePage(ObjectPropertiesPageEventArgs e) => Refresh(Capture(e));

    public override bool OnActivate(bool active) => _frame.Activated(active);

    public override void OnHelp() => ignore(Session.Run(_page.ShowHelp));

    public override Result RunScript(ObjectPropertiesPageEventArgs e) => HostedView.Scripted(_page, Calls.Of(() => e.Document), Targets(IO.pure(Some(Capture(e)))));

    // --- [TARGETS]

    private PageContext Capture(ObjectPropertiesPageEventArgs e) {
        Seq<RhinoObject> rows = Conversions.Rows(e.Objects).Strict();
        return new(e.DocRuntimeSerialNumber, rows, Selection.Of(rows, SupportsSubObjects), Optional(e.Viewport));
    }

    private RowScope Scope(IO<Option<PageContext>> read) => new(_page.Identity, _context.Bind(static held => held.Document), Targets(read));

    private CommitMode.Targets Targets(IO<Option<PageContext>> read)
        => new(read.Map(static current => current.Map(static held => held.Objects).IfNone([])).OnMainThread,
            read.Map(static current => current.Bind(static held => held.Viewport)).OnMainThread) {
            Selected = read.Map(static current => current.Map(static held => held.Selection).IfNone(Selection.Empty)).OnMainThread,
            Modify = edit => Calls.Captured<ObjectPropertiesPageEventArgs, Unit>(callback => ModifyPage(args => callback(args)),
                args => (Scopes.Changed(() => _editing, active => _editing = active, value: true) >> edit).Bracket()
                    .Ensuring(IO.lift(() => UpdatePage(args)))).OnMainThread,
        };

    private void Refresh(PageContext current) {
        _context = Some(current);
        ignore(Conversions.Present(!_editing, _frame).Iter(static frame => frame.Reread()));
    }

    private IO<Unit> Changes
        => (DocumentEvents.AttributesChanged.Choose(static args => Some((Serial: args.DocumentSerialNumber, Id: Some(args.RhinoObject.Id))))
            + DocumentEvents.ObjectReplacing.Choose(static args => Some((Serial: args.DocumentSerialNumber, Id: Some(args.ObjectId))))
            + DocumentEvents.SelectionChanged.Choose(static args => Some((Serial: args.DocumentSerial, Id: Option<Guid>.None))))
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
        _frame.Dispose();
    }
}
