using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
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
    private readonly HostView.PropertiesPage _page;
    private readonly ObjectPropertiesPageEventArgs _context;
    private readonly CommitMode.Targets _targets;
    private readonly PageFrame _frame;

    internal DefinedPropertiesPage(HostView.PropertiesPage page) {
        _page = page;
        _context = new ObjectPropertiesPageEventArgs(this);
        _targets = new CommitMode.Targets(
            IO.lift(() => toSeq(_context.Objects)).OnMainThread,
            IO.lift(() => Optional(_context.Viewport)).OnMainThread);
        _frame = new PageFrame(Mounting);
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

    public override bool ShouldDisplay(ObjectPropertiesPageEventArgs e)
        => Session.Run(IO.lift(() => _page.Subject switch {
            PageSubject.Objects => base.ShouldDisplay(e),
            PageSubject.Viewport { ViewportTypes: var types } => Optional(e.Viewport).Exists(port => types.Exists(held => held == port.ViewportType)),
        }).Bind(subject => subject ? RowRule.Applies(_page.Visible, Scope(e.Document)) : IO.pure(value: false))).IfFail(alternative: false);

    public override void UpdatePage(ObjectPropertiesPageEventArgs e) => _frame.Reread();

    public override bool OnActivate(bool active) => _frame.Activated(active);

    public override void OnHelp() => ignore(Session.Run(HelpTopic.Shown(_page.Help)));

    public override Result RunScript(ObjectPropertiesPageEventArgs e) => HostedView.Scripted(_page, Calls.Of(() => e.Document), _targets);

    public void Dispose() => _frame.Dispose();

    // --- [MOUNTING]

    private RowScope Scope(RhinoDoc? document) => new(_page.Identity, Optional(document), _targets);

    private IO<Mounted> Mounting()
        => from scope in IO.lift(() => Scope(_context.Document))
           from mounted in HostedView.Opened(_page, scope)
           select _page.Subject is PageSubject.Objects
               ? mounted with { Listen = mounted.Listen >> Changes(mounted) }
               : mounted;

    private IO<Unit> Changes(Mounted mounted)
        => (DocumentEvents.AttributesChanged.Choose(static args => Some((Document: args.DocumentSerialNumber, Id: args.RhinoObject.Id)))
            + DocumentEvents.ObjectReplacing.Choose(static args => Some((Document: args.DocumentSerialNumber, Id: args.ObjectId))))
            .PerTurn
            .Within(changed =>
                from document in IO.lift(() => _context.DocRuntimeSerialNumber)
                let ids = toHashSet(changed.Filter(row => row.Document == document).Map(static row => row.Id))
                from targets in ids.IsEmpty ? IO.pure(Seq<RhinoObject>()) : _targets.Objects
                from refreshed in when(targets.Exists(target => ids.Contains(target.Id)), mounted.Reread).As()
                select unit);
}
