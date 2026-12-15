using System.Globalization;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI.Views;
using Rhino;
using Rhino.Render;
using Rhino.Render.DataSources;
using Rhino.UI;
using Rhino.UI.Controls;
using Rhino.UI.Controls.DataSource;

namespace Rasm.RhinoCommon.Render.Views;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ProviderId<T>(Guid Id) where T : class;

internal static class Provider {
    public static readonly ProviderId<RhinoSettings> RhinoSettings = new(ProviderIds.RhinoSettings);
    public static readonly ProviderId<IDisposable> PostEffects = new(ProviderIds.RdkRenderingPostEffects);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RenderHosts {

    // --- [FINDS]

    public static IO<Option<T>> Find<T>(Guid session) where T : class
        => IO.lift(() => Session.PlugIn.Map(plugIn =>
                Optional(RenderTabs.FromRenderSessionId(plugIn, typeof(T), session) as T)
                || Optional(RenderPanels.FromRenderSessionId(plugIn, typeof(T), session)).Bind(static instance => Optional(PanelObject(instance) as T))))
            .OnMainThread;

    // --- [ACCESSORS]

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    [return: UnsafeAccessorType("Rhino.Render.RenderPanelData, RhinoCommon")]
    internal static extern object? FindExistingPanelData(RenderPanels? owner, Guid pluginId, Guid tabId);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    internal static extern Guid SidePaneUiIdFromPanelObject([UnsafeAccessorType("Rhino.Render.RenderPanelInstances, RhinoCommon")] object instances, object panelObject);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_PanelObject")]
    private static extern object PanelObject([UnsafeAccessorType("Rhino.UI.PanelInstance, RhinoCommon")] object instance);
}

internal static class SectionModels {

    // --- [DATA]

    public static IO<TResult> Read<T, TResult>(ICollapsibleSection section, ProviderId<T> provider, Func<T, IO<TResult>> read) where T : class
        => Model(section).Bind(model => Data(model, provider, forWrite: false)).Bind(read);

    public static IO<TResult> Write<T, TResult>(ICollapsibleSection section, ProviderId<T> provider, Func<T, IO<TResult>> edit) where T : class
        => Model(section).Bind(model =>
            (from data in Data(model, provider, forWrite: true)
             from edited in edit(data)
             from committed in IO.lift(() => model.Commit(provider.Id))
             select edited)
            .Catch(error => IO.lift(() => model.Discard(provider.Id)) >> IO.fail<TResult>(error))
            .As());

    public static IO<T> UndoRecord<T>(ICollapsibleSection section, string description, IO<T> body)
        => Model(section).Bind(model => use(() => new UndoRecord(description, model)).Bind(_ => body).Bracket());

    public static HostEvent<Guid> DataChanged(EtoCollapsibleSection section)
        => HostEvent.Of<Rhino.UI.Controls.DataSource.EventArgs>(h => section.DataChanged += h, h => section.DataChanged -= h).Choose(static args => Some(args.DataType));

    private static IO<IRdkViewModel> Model(ICollapsibleSection section) => Products.Of(() => section.ViewModel);

    private static IO<T> Data<T>(IRdkViewModel model, ProviderId<T> provider, bool forWrite) where T : class
        => IO.lift(() => Conversions.Required(model.GetData(provider.Id, forWrite, bAutoChangeBracket: true), subject: provider.Id).Bind(data => Conversions.Cast<T>(data, provider.Id)));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class DefinedTab<TSelf>(RhinoDoc document) : HostedPanel<TSelf, HostView.Tab>(document, HostedView.Styled)
    where TSelf : DefinedTab<TSelf>, IDefined<HostView.Tab> {
    public IO<Option<RenderFrame>> Frame
        => IO.lift(() => Conversions.Present(RenderTabs.SessionIdFromTab(this)).Bind(static session => Optional(RenderWindow.FromSessionId(session))).Map(RenderFrame.Of)).OnMainThread;

    public void OnVisibilityChanged(bool visible) => ignore(Session.Run(Hosted.Showing(visible)));

    public void TabActivated(uint state) => ignore(Session.Run(Hosted.Showing(state is not 0)));

    public void DisplayData() => Hosted.Reread();

    public void DoHelp() => ignore(Session.Run(HelpTopic.Shown(TSelf.Definition.Help)));

    public void Destroy() => Dispose();
}

public abstract class DefinedPane<TSelf>(RhinoDoc document) : HostedPanel<TSelf, HostView.Pane>(document, HostedView.Styled)
    where TSelf : DefinedPane<TSelf>, IDefined<HostView.Pane> {
    public IO<Option<RenderFrame>> Frame
        => IO.lift(() => Session.PlugIn.Map(plugIn => Optional(RenderHosts.FindExistingPanelData(owner: null, plugIn.Id, typeof(TSelf).GUID))
                .Bind(data => Conversions.Present(RenderHosts.SidePaneUiIdFromPanelObject(data, this)))
                .Bind(static session => Optional(RenderWindow.FromSessionId(session)))
                .Map(RenderFrame.Of)))
            .OnMainThread;

    public void OnVisibilityChanged(bool visible) => ignore(Session.Run(Hosted.Showing(visible)));

    public void Destroy() => Dispose();
}

internal sealed class DefinedContentSection : EtoContentUISection3, ICollapsibleSection {

    // --- [STATE]

    private readonly HostView.ContentSection _view;
    private readonly HostedSection _hosted;

    internal DefinedContentSection(HostView.ContentSection view)
        => (_view, _hosted) = (view, new HostedSection(this, view.Actions, Some(ProviderIds.ContentSelection), () => Excluded, visible: true, Realized(view)));

    // --- [IDENTITY]

    Guid ICollapsibleSection.Id => _view.Identity.GUID;

    public override string SettingsTag => _view.Identity.GUID.ToString("D", CultureInfo.InvariantCulture);

    public override LocalizeStringPair Caption => _view.Title;

    public override Guid PlugInId => Session.PlugIn.Map(static plugIn => plugIn.Id).IfFail(Guid.Empty);

    public override int SectionHeight => _hosted.Height;

    public override bool Hidden => Excluded || _hosted.Hidden;

    public override IHeaderButtonHandler NewHeaderButtonHandler() => _hosted.Header.IfNone(base.NewHeaderButtonHandler);

    // --- [CALLBACKS]

    public override void UpdateView(uint flags) => _hosted.Reread();

    private IO<Seq<RenderContent>> Selected => use(GetSelection).Map(static selection => Conversions.Rows(selection)).Bracket();

    private bool Excluded => base.Hidden || !Session.Run(Selected).Exists(selected => selected.ForAll(_view.Scope.Covers));

    private IO<Mounted> Realized(HostView.ContentSection view)
        => from selected in Selected
           from mounted in HostedView.Opened(view, new RowScope(view.Identity, selected.Head.Bind(static content => Optional(content.DocumentOwner)), new CommitMode.Contents(Selected)))
           select mounted;

    // --- [RELEASE]

    protected override void Dispose(bool disposing) {
        Conversions.Present(disposing, _hosted).Iter(static held => held.Dispose());
        base.Dispose(disposing);
    }
}
