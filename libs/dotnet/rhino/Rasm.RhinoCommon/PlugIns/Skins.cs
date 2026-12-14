using System.Reflection;
using Eto.Drawing;
using Eto.Forms;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Inputs;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Resources;
using Rhino.Runtime;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.PlugIns;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed partial class SkinBody {

    // --- [STATE]

    [RegularUnion(SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
    private abstract partial record SkinLoad {
        public Option<int> Percent
            => Switch(
                starting: static _ => Option<int>.None,
                loading: static loading => Some(Math.Min(loading.Ended * 100 / loading.Expected, 100)),
                ready: static _ => Option<int>.None);

        public sealed record Starting : SkinLoad;

        public sealed record Loading(int Expected, Option<string> Current, int Ended) : SkinLoad;

        public sealed record Ready : SkinLoad;
    }

    private sealed record Splash(Form Window, Label Status, ProgressBar Bar);

    private readonly Atom<SkinLoad> _load = Atom<SkinLoad>(new SkinLoad.Starting());
    private readonly Ref<Option<Owned<Splash>>> _splash = Ref(Option<Owned<Splash>>.None);

    private readonly Func<bool> _hasBootSplash;
    private readonly Action<int> _setBootSplashProgress;
    private readonly Action _dismissBootSplash;
    private readonly Func<string, RhinoDoc?> _openNewDocument;
    private readonly Type _implementation;
    private readonly Memo<SkinDefinition> _definition;

    internal SkinBody(Skin host, Type implementation, Func<SkinDefinition> definition, Func<bool> hasBootSplash, Action<int> setBootSplashProgress, Action dismissBootSplash, Func<string, RhinoDoc?> openNewDocument) {
        (_implementation, _definition, _hasBootSplash, _setBootSplashProgress, _dismissBootSplash, _openNewDocument) = (implementation, memo(definition), hasBootSplash, setBootSplashProgress, dismissBootSplash, openNewDocument);
        Session.RunSafe(
            Session.Bind(host, implementation).Bind(static _ => Subscriptions.On<EventHandler, EventArgs>(static h => RhinoApp.Closing += h, static h => RhinoApp.Closing -= h, static handler => handler.Invoke)
                .Within(static _ => Session.Close).Scoped()),
            CancellationToken.None).ThrowIfFail();
    }

    // --- [IDENTITY]

    public string ApplicationName
        => _definition.Value.ApplicationName.IfNone(() => Optional(_implementation.Assembly.GetCustomAttribute<AssemblyTitleAttribute>()).Map(static title => title.Title)
            .IfNone(() => _implementation.Assembly.GetName().Name ?? _implementation.Name));

    public System.Drawing.Bitmap? MainRhinoIcon
        => Session.Run(
            IconResource.PlugIn(_implementation.Assembly).Traverse(static art => IconSlot.Application.Square.Bind(pixels => Icons.Raster(art, pixels))).As(),
            Option<System.Drawing.Bitmap>.None).ValueUnsafe();

    private IO<Option<Control>> Mark
        => _definition.Value.Splash.Match(
            Some: static content => content.Map(static control => Some(control)),
            None: () =>
                IconResource.PlugIn(_implementation.Assembly).TraverseM(static art => Icons.Frames(art, IconSlot.Splash).Bind(static icon => use(() => new ImageView { Image = icon })))
                    .As().Map(static view => view.Map(static image => (Control)image)));

    // --- [LOADS]

    public void OnBeginLoadAtStartPlugIns(int expectedCount)
        => Session.Run(Advanced(current => expectedCount > 0 ? new SkinLoad.Loading(expectedCount, None, Ended: 0) : current) >> PlugInRegistry.LoadPlugIns(_definition.Value.PlugIns));

    public void OnBeginLoadPlugIn(string description)
        => Session.Run(Advanced(current => current.SwitchPartially(description, @default: static (_, held) => held, loading: static (caption, loading) => loading with { Current = Some(caption) })));

    public void OnEndLoadPlugIn()
        => Session.Run(Advanced(static current => current.SwitchPartially(@default: static held => held, loading: static loading => loading with { Ended = loading.Ended + 1 }))
            .Bind(next => IO.lift(() => next.Percent.Iter(_setBootSplashProgress))));

    public void OnEndLoadAtStartPlugIns() => Session.Run(Advanced(static _ => new SkinLoad.Ready()).Bind(_ => IO.lift(_dismissBootSplash)));

    private IO<SkinLoad> Advanced(Func<SkinLoad, SkinLoad> transition)
        => from next in _load.SwapIO(transition)
           from shown in IO.lift(() => {
               _splash.Value.Iter(owned => {
                   Refresh(next, owned.Value.Status, owned.Value.Bar);
                   Placed(owned.Value.Window, Size.Max(owned.Value.Window.ClientSize, Size.Ceiling(owned.Value.Window.Content.GetPreferredSize())));
               });
               Application.Instance.RunIteration();
           })
           select next;

    // --- [HOOKS]

    public void OnMainFrameWindowCreated() => Session.Run(_definition.Value.MainFrameCreated);

    public void OnLicenseCheckCompleted() => Session.Run(_definition.Value.LicenseChecked);

    public void OnBuiltInCommandsRegistered() => Session.Run(_definition.Value.CommandsRegistered);

    // --- [SPLASH]

    public void ShowSplash()
        => Session.Run(unless(_hasBootSplash(), Products.Replace(_splash, Splashed).Scoped().Bind(static _ => IO.lift(static () => Application.Instance.RunIteration()))).As());

    public void HideSplash() => Session.Run(Products.Clear(_splash).Scoped());

    private IO<Splash> Splashed
        => from mark in Mark
           from status in use(static () => new Label { Font = EtoFonts.NormalFont, TextAlignment = TextAlignment.Center })
           from bar in use(static () => new ProgressBar())
           from detail in use(() => new StackLayout(status, bar) {
               Spacing = RhinoLayout.StackedSpacing(Orientation.Vertical, RhinoLayout.SpacingType.Dialog),
               HorizontalContentAlignment = HorizontalAlignment.Stretch,
           })
           from content in Layout(mark, detail)
           from window in use(() => new Form {
               Title = ApplicationName, WindowStyle = WindowStyle.None, Resizable = false, Minimizable = false, Maximizable = false, ShowInTaskbar = false, Topmost = true,
               Content = content,
           }, static form => {
               form.Close();
               form.Content = null;
               form.Dispose();
           })
           from shown in IO.lift(() => {
               Refresh(_load.Value, status, bar);
               window.UseRhinoStyle();
               Placed(window, Size.Ceiling(content.GetPreferredSize()));
               window.Show();
           })
           select new Splash(window, status, bar);

    // --- [HELP]

    public void ShowHelp()
        => Session.Run(
            from mark in Mark
            from detail in _definition.Value.About.IfNone(static () =>
                use(static () => new Label { Text = LocalText.Of("Rhino {0}", arguments: [RhinoApp.Version]).Local, Font = EtoFonts.NormalFont, TextAlignment = TextAlignment.Center })
                    .Map(static label => (Control)label))
            from content in Layout(mark, detail)
            from dialog in use(() => new Dialog { Title = ApplicationName, Resizable = false, Content = content }, static dialog => {
                dialog.Content = null;
                dialog.Dispose();
            })
            from shown in IO.lift(() => {
                dialog.UseRhinoStyle();
                dialog.ShowModal(RhinoEtoApp.MainWindow);
            })
            select shown);

    // --- [DOCUMENTS]

    public void ShowChooseTemplate()
        => Session.Run(
            Chosen(
                from paths in Showing.ShowOpenFileDialog(() => new() {
                    Title = LocalText.Of("New from Template").Local,
                    Filter = Showing.Filter(Seq((LocalText.Of("Rhino Templates").Local, Seq(".3dm")))),
                    InitialDirectory = _definition.Value.TemplateFolder.IfNone(static () => FileSettings.TemplateFolder),
                })
                from opened in paths.MapM(path => IO.lift(() => Conversions.Required(_openNewDocument(path))))
                select unit));

    public void ShowChooseRecent()
        => Session.Start(
            Chosen(
                from recent in _definition.Value.Recent
                from opened in recent.Map(static path => new ChoiceItem<string>(path, path)).AsIterableNE().TraverseM(Reopened).As()
                select unit));

    private static IO<Unit> Chosen(IO<Unit> choice) => choice | @catch(Errors.Cancelled, IO.pure(unit));

    private static IO<Unit> Reopened(IterableNE<ChoiceItem<string>> items)
        => from path in Showing.ShowListBox(LocalText.Of("Open Recent"), LocalText.Of("Choose a file to open"), items, None)
           from existing in IO.lift(InputPath.Of(path))
           from document in Documents.With(new DocumentSource.Opened(existing), static _ => IO.pure(unit))
           select document;

    // --- [LAYOUT]

    private static void Refresh(SkinLoad state, Label status, ProgressBar bar) {
        status.Text = state.Switch(
            starting: static _ => LocalText.Of("Starting"),
            loading: static loading => loading.Current.Match(
                Some: static plugIn => LocalText.Of("Loading {0}", arguments: [plugIn]),
                None: static () => LocalText.Of("Loading plug-ins")),
            ready: static _ => LocalText.Of("Preparing viewports")).Local;
        bar.Indeterminate = state.Percent.IsNone;
        state.Percent.Iter(percent => bar.Value = percent);
    }

    private IO<StackLayout> Layout(Option<Control> mark, Control detail)
        => use(() => new Label { Text = ApplicationName, Font = EtoFonts.HeadingFont }).Bind(heading => use(() => new StackLayout([.. mark.ToSeq().Map<StackLayoutItem>(static control => control), heading, new StackLayoutItem(detail, HorizontalAlignment.Stretch)]) {
            Padding = RhinoLayout.Padding(RhinoLayout.PaddingType.Dialog),
            Spacing = RhinoLayout.StackedSpacing(Orientation.Vertical, RhinoLayout.SpacingType.Dialog),
            HorizontalContentAlignment = HorizontalAlignment.Center,
        }));

    private static void Placed(Form window, Size client) {
        window.ClientSize = client;
        window.Location = Eto.Drawing.Point.Round(Screen.PrimaryScreen.WorkingArea.Center - (SizeF)window.Size / 2f);
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class PlugInShell {

    public static SkinBody Skin<TDefinition>(Skin host, Func<bool> hasBootSplash, Action<int> setBootSplashProgress, Action dismissBootSplash, Func<string, RhinoDoc?> openNewDocument)
        where TDefinition : IDefined<SkinDefinition>
        => new(host, typeof(TDefinition), static () => TDefinition.Definition, hasBootSplash, setBootSplashProgress, dismissBootSplash, openNewDocument);
}
