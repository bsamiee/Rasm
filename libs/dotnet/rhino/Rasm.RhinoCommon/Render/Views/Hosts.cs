using System.Globalization;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Rows;
using Rhino;
using Rhino.Render;
using Rhino.UI;
using Rhino.UI.Controls;
using Rhino.UI.Controls.DataSource;

namespace Rasm.RhinoCommon.Render.Views;

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class DefinedTab<TSelf>(RhinoDoc document) : HostedPanel<TSelf, View.Tab>(document, HostedView.Styled) where TSelf : DefinedTab<TSelf>, IDefined<View.Tab> {
    public IO<Option<RenderWindow>> Window => IO.lift(() => Conversions.Present(RenderTabs.SidePaneUiIdFromTab(this)).Bind(static id => Optional(RenderWindow.FromSessionId(id))));

    public void OnVisibilityChanged(bool visible) => Hosted.Shown(visible);

    public void TabActivated(uint state) => Hosted.Shown(state != 0);

    public void DisplayData() => Hosted.Reread();

    public void DoHelp() => Session.Run(HelpTopic.Shown(TSelf.Definition.Help));

    public void Destroy() => Dispose();
}

public abstract class DefinedPane<TSelf>(RhinoDoc document) : HostedPanel<TSelf, View.Pane>(document, HostedView.Styled) where TSelf : DefinedPane<TSelf>, IDefined<View.Pane> {
    public IO<Option<RenderWindow>> Window
        => IO.lift(() => Optional(RenderViewInstances.FindExistingPanelData(owner: null, Session.PlugIn.Id, typeof(TSelf).GUID))
            .Bind(data => Conversions.Present(RenderViewInstances.SidePaneUiIdFromPanelObject(data, this)))
            .Bind(static id => Optional(RenderWindow.FromSessionId(id))));

    public void OnVisibilityChanged(bool visible) => Hosted.Shown(visible);

    public void Destroy() => Dispose();
}

internal sealed class DefinedContentSection : EtoContentUISection3, ICollapsibleSection {
    private readonly View.ContentSection _row;
    private readonly Guid _id;
    private readonly HostedSection _hosted;

    internal DefinedContentSection(View.ContentSection row) {
        (_row, _id) = (row, row.Identity.GUID);
        _hosted = new HostedSection(this, row.Actions, Some(ProviderIds.ContentSelection), () => Excluded, visible: true, Realized);
    }

    Guid ICollapsibleSection.Id => _id;

    public override string SettingsTag => _id.ToString("D", CultureInfo.InvariantCulture);

    public override LocalizeStringPair Caption => LocalText.Of(_row.Caption);

    public override Guid PlugInId => Session.PlugIn.Id;

    public override int SectionHeight => _hosted.Height;

    public override bool Hidden => Excluded || _hosted.Hidden;

    public override IHeaderButtonHandler NewHeaderButtonHandler() => _hosted.Header.IfNone(base.NewHeaderButtonHandler);

    public override void UpdateView(uint flags) => _hosted.Reread();

    private bool Excluded => base.Hidden || !Selected.Head.ForAll(_row.Scope.Covers);

    private Seq<RenderContent> Selected => toSeq(GetSelection());

    private IO<ViewBody> Realized
        => from rows in RowScope.Open(Selected.Head.Bind(static content => Optional(content.DocumentOwner)), new CommitMode.Contents(this))
           from held in ViewBody.Realize(_row, _row.Actions, rows)
           from fields in FieldChanges(rows)
           select held;

    private IO<Unit> FieldChanges(RowScope rows)
        => from attached in Subscriptions.On<RenderContentFieldChangedEventArgs>(static h => RenderContent.ContentFieldChanged += h, static h => RenderContent.ContentFieldChanged -= h)
            .Documents(static args => args.Document)
            .Coalesced(static args => EntryKey.Named(EntryKey.TypeOwner(args.Content.TypeId), args.FieldName), static args => args.Content.Id)
            .Attach(changed => IO.lift(() => toHashSet(Selected.Map(static content => content.Id))).Bind(selected => rows.Changed(toSeq(changed.Filter(selected.Contains).Keys))))
           select unit;

    protected override void Dispose(bool disposing) {
        Conversions.Present(disposing, _hosted).Iter(static held => held.Dispose());
        base.Dispose(disposing);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RenderViewInstances {
    extension(RenderTabs) {
        public static IO<Option<T>> FindTab<T>(Guid session) where T : DefinedTab<T>, IDefined<View.Tab>
            => IO.lift(() => Optional(RenderTabs.FromRenderSessionId(Session.PlugIn, typeof(T), session) as T)).OnUiThread();
    }

    extension(RenderPanels) {
        public static IO<Option<T>> FindPane<T>(Guid session) where T : DefinedPane<T>, IDefined<View.Pane>
            => IO.lift(() => Optional(RenderPanels.FromRenderSessionId(Session.PlugIn, typeof(T), session))
                .Bind(static instance => Optional(PanelObject(instance) as T))).OnUiThread();
    }

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    [return: UnsafeAccessorType("Rhino.Render.RenderPanelData, RhinoCommon")]
    internal static extern object? FindExistingPanelData(RenderPanels? owner, Guid pluginId, Guid tabId);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    internal static extern Guid SidePaneUiIdFromPanelObject([UnsafeAccessorType("Rhino.Render.RenderPanelInstances, RhinoCommon")] object instances, object panelObject);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_PanelObject")]
    private static extern object PanelObject([UnsafeAccessorType("Rhino.UI.PanelInstance, RhinoCommon")] object instance);
}
