using System.Globalization;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Views;
using Rhino.Render;
using Rhino.Render.DataSources;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ContentSection(HostView.Section View, ContentScope Scope) {
    public IO<Unit> Registered
        => when(View.Presentation.Platforms.IsCurrent,
            HostEvent.Of<AddCustomUISectionsEventArgs>(static h => AddCustomUISections.OnAddCustomUISections += h, static h => AddCustomUISections.OnAddCustomUISections -= h)
                .Within(args => IO.lift(() => { args.ExpandableContentUI.AddSection(new DefinedContentSection(this)); }))).As();
}

internal sealed class DefinedContentSection : EtoContentUISection3, ICollapsibleSection {
    private readonly ContentSection _section;
    private readonly HostedSection _hosted;

    internal DefinedContentSection(ContentSection section) {
        _section = section;
        _hosted = new HostedSection(this, section.View.Actions, Some(SectionModels.DataChanged(this, ProviderIds.ContentSelection)), () => Excluded, visible: true,
            Selected.Bind(selected => section.View.Open(
                new RowScope(section.View.Identity, selected.Head.Bind(static content => Optional(content.DocumentAssoc)), new CommitMode.Contents(Selected)))));
    }

    // --- [IDENTITY]

    Guid ICollapsibleSection.Id => _section.View.Identity.GUID;

    public override string SettingsTag => _section.View.Identity.GUID.ToString("D", CultureInfo.InvariantCulture);

    public override LocalizeStringPair Caption => _section.View.Title;

    public override Guid PlugInId => Session.Product.IfFail(Guid.Empty);

    public override int SectionHeight => _hosted.Height;

    public override bool Hidden => Excluded || _hosted.Hidden;

    public override IHeaderButtonHandler NewHeaderButtonHandler() => _hosted.Header.IfNone(base.NewHeaderButtonHandler);

    // --- [CALLBACKS]

    public override void UpdateView(uint flags) => _hosted.Reread();

    private IO<Seq<RenderContent>> Selected => use(GetSelection).Map(static selection => Conversions.Rows(selection)).Bracket();

    private bool Excluded => base.Hidden || !Session.Run(Selected).Exists(_section.Scope.Covers);

    // --- [CLEANUP]

    protected override void Dispose(bool disposing) {
        Conversions.Present(disposing, _hosted).Iter(static held => held.Dispose());
        base.Dispose(disposing);
    }
}
