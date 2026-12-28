using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI.Views;
using Rhino;
using Rhino.PlugIns;
using Rhino.Render;
using Rhino.Render.DataSources;
using Rhino.UI;
using Rhino.UI.Controls;
using Rhino.UI.Controls.DataSource;

namespace Rasm.RhinoCommon.Render;

// --- [VALUES] --------------------------------------------------------------------------

internal static class Provider {
    public static readonly ProviderId<RhinoSettings> RhinoSettings = new(ProviderIds.RhinoSettings);
    public static readonly ProviderId<IDisposable> PostEffects = new(ProviderIds.RdkRenderingPostEffects);
}

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ProviderId<T>(Guid Id) where T : class;

public enum EngineScope { Own, Every }

public closed record RenderWindowView {
    public sealed record Tab : RenderWindowView;

    public sealed record Pane : RenderWindowView {
        public required bool InitialShow { get; init; }
        public RenderPanels.ExtraSidePanePosition Position { get; init; } = RenderPanels.ExtraSidePanePosition.Left;
    }

    public required HostView.Section View { get; init; }
    public required EngineScope Scope { get; init; }
}

public abstract class RenderWindowFrame : HostFrame, IHelp {
    private readonly HostView _view;

    private protected RenderWindowFrame(HostView view, RhinoDoc document, Func<object, Fin<Option<Guid>>> session)
        : base(() => view.Open(new RowScope(view.Identity, Some(document), new CommitMode.Immediate())).Bind(static mounted => mounted.Styled).Map(static mounted => mounted with {
            Listen = mounted.Listen >> RhinoTheme.Changed.Within(_ => mounted.Reread.OnMainThread),
        })) {
        _view = view;
        Frame = IO.lift(() => session(this)).Map(static id => id.Bind(static key => Optional(RenderWindow.FromSessionId(key))).Map(RenderFrame.Of)).OnMainThread;
    }

    public IO<Option<RenderFrame>> Frame { get; }

    public string HelpUrl => _view.HelpUrl;

    public void OnVisibilityChanged(bool visible) => ignore(Session.Run(Showing(visible)));

    public void DoHelp() => ignore(Session.Run(_view.ShowHelp));

    public void Destroy() => Dispose();
}

public abstract class DefinedTab<TSelf>(RhinoDoc document) : RenderWindowFrame(TSelf.Definition.View, document, static tab => Conversions.Present(RenderTabs.SessionIdFromTab(tab)))
    where TSelf : DefinedTab<TSelf>, IDefined<RenderWindowView.Tab> {
    public void TabActivated(uint state) => OnVisibilityChanged(state is not 0);

    public void DisplayData() => Reread();
}

public abstract class DefinedPane<TSelf>(RhinoDoc document) : RenderWindowFrame(TSelf.Definition.View, document, static pane =>
    Session.Product.Map(product => Optional(RenderHosts.FindExistingPanelData(owner: null, product, typeof(TSelf).GUID))
        .Bind(data => Conversions.Present(RenderHosts.SidePaneUiIdFromPanelObject(data, pane)))))
    where TSelf : DefinedPane<TSelf>, IDefined<RenderWindowView.Pane>;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RenderHosts {
    extension(EngineScope scope) {
        internal bool AlwaysShow => scope is EngineScope.Every;

        internal unsafe IO<Guid> EngineId => scope switch {
            EngineScope.Own => IO.lift(static () => Session.Product),
            EngineScope.Every => IO.lift(static () => Native.Value<Guid>(EngineScope.Every, HostNative.rhino_universal_render_engine_read)),
        };
    }

    internal static IO<Unit> Register(RenderTabs tabs, Seq<RenderWindowView.Tab> views)
        => Registered(views, (tab, plugIn) =>
            from engine in tab.Scope.EngineId
            from icon in tab.View.Presentation.Icon.Traverse(static art => Icons.DrawingIcon(art, IconSlot.RenderTab)).As()
            from registered in IO.lift(() => { tabs.RegisterTab(plugIn, tab.View.Identity, engine, tab.View.Title.Local, icon.ValueUnsafe()); })
            select registered);

    internal static IO<Unit> Register(RenderPanels panes, Seq<RenderWindowView.Pane> views)
        => Registered(views, (pane, plugIn) => pane.Scope.EngineId.Bind(engine => IO.lift(() => {
            panes.RegisterPanel(plugIn, RenderPanelType.RenderWindow, pane.View.Identity, engine, pane.View.Title.Local, pane.Scope.AlwaysShow, pane.InitialShow, pane.Position);
        })));

    internal static IO<Unit> Mount(Seq<HostView.Section> views, ICollection<ICollapsibleSection> into)
        => IO.lift(() => views.Filter(static view => view.Presentation.Platforms.IsCurrent).Iter(view => into.Add(new DefinedSection(view, held =>
            SectionModels.Read(held, Provider.RhinoSettings, static settings =>
                    IO.lift(() => Conversions.Required(Optional(settings.ActiveView()).Map(static active => active.Document))))
                .Bind(document => view.Open(new RowScope(view.Identity, Some(document), new CommitMode.Immediate())))))));

    private static IO<Unit> Registered<T>(Seq<T> views, Func<T, PlugIn, IO<Unit>> register) where T : RenderWindowView
        => when(!views.IsEmpty, IO.lift(static () => Session.PlugIn).Bind(plugIn => Calls.Each(views.Filter(static row => row.View.Presentation.Platforms.IsCurrent)
            .Map(row => register(row, plugIn).MapFail(error => error.HasException<ArgumentException>() ? Fault.Of(RhinoReason.Unsupported, row.View.Identity, inner: error) : error)))
            .Map(static _ => unit))).As().OnMainThread;

    public static IO<Option<T>> Find<T>(Guid session) where T : class
        => IO.lift(() => Session.PlugIn.Map(plugIn =>
                Optional(RenderTabs.FromRenderSessionId(plugIn, typeof(T), session) as T)
                || Optional(RenderPanels.FromRenderSessionId(plugIn, typeof(T), session)).Bind(static instance => Optional(PanelObject(instance) as T))))
            .OnMainThread;

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    [return: UnsafeAccessorType("Rhino.Render.RenderPanelData, RhinoCommon")]
    internal static extern object? FindExistingPanelData(RenderPanels? owner, Guid pluginId, Guid tabId);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    internal static extern Guid SidePaneUiIdFromPanelObject([UnsafeAccessorType("Rhino.Render.RenderPanelInstances, RhinoCommon")] object instances, object panelObject);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_PanelObject")]
    private static extern object PanelObject([UnsafeAccessorType("Rhino.UI.PanelInstance, RhinoCommon")] object instance);
}

internal static class SectionModels {
    public static IO<TResult> Read<T, TResult>(ICollapsibleSection section, ProviderId<T> provider, Func<T, IO<TResult>> read) where T : class
        => With(section, provider, read, write: false);

    public static IO<TResult> Write<T, TResult>(ICollapsibleSection section, ProviderId<T> provider, Func<T, IO<TResult>> edit) where T : class
        => With(section, provider, edit, write: true);

    private static IO<TResult> With<T, TResult>(ICollapsibleSection section, ProviderId<T> provider, Func<T, IO<TResult>> useData, bool write) where T : class
        => (from model in Calls.Of(() => section.ViewModel)
            from data in IO.lift(() => Conversions.Required(model.GetData(provider.Id, write, bAutoChangeBracket: true), subject: provider.Id))
            from discard in when(write, Scopes.Released(() => model.Discard(provider.Id))).As()
            from typed in IO.lift(() => Conversions.Cast<T>(data, provider.Id))
            from result in useData(typed)
            from committed in when(write, IO.lift(() => model.Commit(provider.Id))).As()
            select result).BracketFail().OnMainThread;

    public static HostEvent<Unit> DataChanged(EtoCollapsibleSection section, Guid provider)
        => HostEvent.Of<Rhino.UI.Controls.DataSource.EventArgs>(h => section.DataChanged += h, h => section.DataChanged -= h)
            .Choose(args => Conversions.Present(args.DataType == provider, unit));
}
