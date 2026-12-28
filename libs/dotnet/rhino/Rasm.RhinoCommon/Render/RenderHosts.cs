using System.Collections.Generic;
using System.ComponentModel;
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

[assembly: InternalsVisibleTo(nameof(HostTypes))]

namespace Rasm.RhinoCommon.Render;

// --- [VALUES] --------------------------------------------------------------------------

internal static class Provider {
    public static readonly ProviderId<RhinoSettings> RhinoSettings = new(ProviderIds.RhinoSettings);
    public static readonly ProviderId<IDisposable> PostEffects = new(ProviderIds.RdkRenderingPostEffects);
}

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ProviderId<T>(Guid Id) where T : class;

[Description("A view of Rhino's render window: a tab, or a pane on a side of the picture. It is told the picture it stands beside")]
public sealed record RenderWindowView(Func<IO<Option<RenderFrame>>, HostView.Section> View) {
    public RenderWindowView(HostView.Section view) : this(_ => view) { }

    [Description("Side of the picture a pane stands on. The view is a tab without one")]
    public Option<RenderPanels.ExtraSidePanePosition> Side { get; init; }

    [Description("Whether a pane is open before a person asks for it")]
    public bool Opens { get; init; }

    [Description("Shows whichever renderer draws, in place of this plug-in's alone")]
    public bool EveryRenderer { get; init; }

    private unsafe IO<Guid> Engine
        => EveryRenderer ? IO.lift(static () => Native.Value<Guid>(nameof(EveryRenderer), HostNative.rhino_universal_render_engine_read)) : IO.lift(static () => Session.Product);

    internal static IO<Unit> Register(RenderTabs tabs, Seq<RenderWindowView> views)
        => Registered(views.Filter(static view => view.Side.IsNone), (_, section, host, engine, plugIn) =>
            from icon in section.Presentation.Icon.Traverse(static art => Icons.DrawingIcon(art, IconSlot.RenderTab)).As()
            from registered in IO.lift(() => { tabs.RegisterTab(plugIn, host, engine, section.Title.Local, icon.ValueUnsafe()); })
            select registered);

    internal static IO<Unit> Register(RenderPanels panes, Seq<RenderWindowView> views)
        => Registered(views.Filter(static view => view.Side.IsSome), (view, section, host, engine, plugIn) => IO.lift(() => view.Side.Iter(side =>
            panes.RegisterPanel(plugIn, RenderPanelType.RenderWindow, host, engine, section.Title.Local, view.EveryRenderer, view.Opens, side))));

    private static IO<Unit> Registered(Seq<RenderWindowView> views, Func<RenderWindowView, HostView.Section, Type, Guid, PlugIn, IO<Unit>> register)
        => when(!views.IsEmpty, IO.lift(static () => Session.PlugIn).Bind(plugIn => Calls.Each(views
            .Map(static view => (View: view, Section: view.View(IO.pure(Option<RenderFrame>.None))))
            .Filter(static row => row.Section.Presentation.Platforms.IsCurrent)
            .Map(row => row.View.Engine.Bind(engine =>
                    register(row.View, row.Section, HostTypes.Identified<RenderWindowFrame>(row.Section.Id, row.Section.Identity.Name, row.View), engine, plugIn))
                .MapFail(error => error.HasException<ArgumentException>() ? Fault.Of(RhinoReason.Unsupported, row.Section.Identity, inner: error) : error)))
            .Map(static _ => unit))).As().OnMainThread;
}

internal abstract class RenderWindowFrame : HostFrame, IHelp {
    private readonly HostView.Section _section;

    private protected RenderWindowFrame(RenderWindowView view) : base(frame => Opened(view, frame)) => _section = view.View(IO.pure(Option<RenderFrame>.None));

    public string HelpUrl => _section.HelpUrl;

    public void OnVisibilityChanged(bool visible) => ignore(Session.Run(Showing(visible)));

    public void TabActivated(uint state) => OnVisibilityChanged(state is not 0);

    public void DisplayData() => Reread();

    public void DoHelp() => ignore(Session.Run(_section.ShowHelp));

    public void Destroy() => Dispose();

    private static IO<Mounted> Opened(RenderWindowView view, HostFrame frame) {
        IO<Option<Guid>> session = view.Side.IsNone
            ? IO.lift(() => Conversions.Present(RenderTabs.SessionIdFromTab(frame)))
            : IO.lift(() => Session.Product.Map(product => Optional(FindExistingPanelData(owner: null, product, frame.GetType().GUID))
                .Bind(data => Conversions.Present(SidePaneUiIdFromPanelObject(data, frame)))));
        return from id in session
               from render in id.Traverse(RenderSession.Find).As()
               from mounted in view.View(session.Map(static held => held.Bind(static key => Optional(RenderWindow.FromSessionId(key))).Map(RenderFrame.Of)).OnMainThread)
                   .Open(render.Flatten().Bind(static found => found.Document)).Bind(static made => made.Styled)
               select mounted with { Listen = mounted.Listen >> RhinoTheme.Changed.Within(_ => mounted.Reread.OnMainThread) };
    }

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod)]
    [return: UnsafeAccessorType("Rhino.Render.RenderPanelData, RhinoCommon")]
    private static extern object? FindExistingPanelData(RenderPanels? owner, Guid pluginId, Guid tabId);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern Guid SidePaneUiIdFromPanelObject([UnsafeAccessorType("Rhino.Render.RenderPanelInstances, RhinoCommon")] object instances, object panelObject);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SectionModels {
    public static IO<Unit> Mount(Seq<HostView.Section> views, ICollection<ICollapsibleSection> into)
        => IO.lift(() => views.Choose(static view => view.Built(held =>
            Read(held, Provider.RhinoSettings, static settings =>
                    IO.lift(() => Conversions.Required(Optional(settings.ActiveView()).Map(static active => active.Document))))
                .Map(document => new RowScope(view.Identity, Some(document))))).Iter(section => into.Add(section)));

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
