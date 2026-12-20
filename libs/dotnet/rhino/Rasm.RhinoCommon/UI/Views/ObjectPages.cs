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
        _frame = new PageFrame(() => HostedView.Opened(page, Scope(IO.lift(() => _context)))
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

    public override void OnHelp() => ignore(Session.Run(HelpTopic.Shown(_page.Help)));

    public override Result RunScript(ObjectPropertiesPageEventArgs e) => HostedView.Scripted(_page, Calls.Of(() => e.Document), Targets(IO.pure(Some(Capture(e)))));

    public void Dispose() {
        _context = None;
        _frame.Dispose();
    }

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
}
