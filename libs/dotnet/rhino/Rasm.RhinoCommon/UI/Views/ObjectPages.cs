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

    public sealed record Viewport(HashSet<ViewportType> ViewportTypes) : PageSubject;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal sealed class DefinedPropertiesPage : ObjectPropertiesPage, IDisposable {

    // --- [STATE]

    private readonly HostView.PropertiesPage _page;
    private readonly CommitMode.Targets _targets;
    private readonly PageFrame _frame;

    internal DefinedPropertiesPage(HostView.PropertiesPage page) {
        ObjectPropertiesPageEventArgs opened = new(this);
        (_page, _targets) = (page, new CommitMode.Targets(IO.lift(() => toSeq(SelectedObjects)), Optional(opened.Viewport)));
        _frame = new PageFrame(() => HostedView.Opened(page, Scope(Optional(opened.Document))).Map(mounted => mounted with { Listen = mounted.Listen >> Refreshing(mounted) }));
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
        => Session.Run(_page.Presentation.Icon.Traverse(icon => Icons.DrawingIcon(icon, sizeInPixels)).As()).IfFail(Option<System.Drawing.Icon>.None).ValueUnsafe();

    public override HostFrame PageControl => _frame.Control;

    private Option<PageSubject.Objects> Objects
        => _page.Subject switch {
            PageSubject.Objects held => Some(held),
            PageSubject.Viewport => None,
        };

    // --- [CALLBACKS]

    public override bool ShouldDisplay(ObjectPropertiesPageEventArgs e)
        => Session.Run(
                from subject in IO.lift(() => _page.Subject switch {
                    PageSubject.Objects => base.ShouldDisplay(e),
                    PageSubject.Viewport { ViewportTypes: var types } => Optional(e.Viewport).Exists(port => types.Contains(port.ViewportType)),
                })
                from shown in iff(subject, _page.Visible.Map(rule => rule.Holds(Scope(Optional(e.Document)))).IfNone(IO.pure(true)), IO.pure(false)).As()
                select shown)
            .IfFail(false);

    public override void UpdatePage(ObjectPropertiesPageEventArgs e) => _frame.Reread();

    public override bool OnActivate(bool active) => _frame.Activated(active);

    public override void OnHelp() => ignore(Session.Run(HelpTopic.Shown(_page.Help)));

    public override Result RunScript(ObjectPropertiesPageEventArgs e) => HostedView.Scripted(_page, IO.lift(() => Conversions.Required(e.Document)), _targets);

    public void Dispose() => _frame.Dispose();

    // --- [MOUNTING]

    private RowScope Scope(Option<RhinoDoc> document) => new(_page.Identity, document, _targets);

    private IO<Unit> Refreshing(Mounted mounted)
        => _page.Subject switch {
            PageSubject.Objects =>
                (HostEvent.Of<RhinoModifyObjectAttributesEventArgs>(static h => RhinoDoc.ModifyObjectAttributes += h, static h => RhinoDoc.ModifyObjectAttributes -= h)
                        .Choose(static args => Some(args.RhinoObject.Id))
                    + HostEvent.Of<RhinoReplaceObjectEventArgs>(static h => RhinoDoc.ReplaceRhinoObject += h, static h => RhinoDoc.ReplaceRhinoObject -= h)
                        .Choose(static args => Some(args.ObjectId)))
                .PerTurn
                .Within(changed => when(IO.lift(() => System.Array.Exists(SelectedObjects, target => changed.Exists(id => id == target.Id))), mounted.Reread).As()),
            PageSubject.Viewport => unitIO,
        };
}
