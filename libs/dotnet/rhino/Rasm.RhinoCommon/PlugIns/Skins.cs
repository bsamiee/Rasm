using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using AppKit;
using Eto.Drawing;
using Eto.Forms;
using Foundation;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.PlugIns;
using Rhino.Runtime;
using Rhino.UI;
using static Eto.Drawing.Point;

namespace Rasm.RhinoCommon.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record SkinLoad {
    public sealed record Starting : SkinLoad;

    public sealed record Loading(int Expected, Option<string> Current, int Ended) : SkinLoad;

    public sealed record Ready : SkinLoad;

    private Option<(long Done, long Total)> Work
        => this switch {
            Loading { Expected: > 0 and var total, Ended: var done } => Some((Done: (long)int.Clamp(done, 0, total), Total: (long)total)),
            Starting or Loading or Ready => None,
        };

    public Option<int> Percent => Work.Map(static work => (int)(work.Done * 100 / work.Total));

    public string Status
        => (this switch {
            Starting => LocalText.Of("Starting"),
            Loading { Current: var current } => current.Match(Some: static plugIn => LocalText.Of("Loading {0}", plugIn), None: static () => LocalText.Of("Loading plug-ins")),
            Ready => LocalText.Of("Preparing viewports"),
        }).Local;
}

public sealed record SkinMembers(Func<bool> HasBootSplash, Action DismissBootSplash, Action<int> SetBootSplashProgress, Func<string, RhinoDoc?> OpenNewDocument);

public sealed record SkinSplash(Control Content, Func<SkinLoad, IO<Unit>> Advanced) {
    public static IO<SkinSplash> Progress { get; }
        = from status in use(static () => new Label { TextAlignment = TextAlignment.Center })
          from bar in use(static () => new ProgressBar { MinValue = 0, MaxValue = 100, Indeterminate = true })
          from content in use(() => new StackLayout(status, bar) { HorizontalContentAlignment = HorizontalAlignment.Stretch, Spacing = 8 })
          select new SkinSplash(content, load => IO.lift(() => {
              status.Text = load.Status;
              bar.Indeterminate = load.Percent.IsNone && load is not SkinLoad.Ready;
              bar.Value = load is SkinLoad.Ready ? bar.MaxValue : load.Percent.IfNone(bar.MinValue);
          }));
}

public sealed record SkinDefinition {
    public Func<Either<Skin, PlugIn>, Assembly, IO<ILogger>> Logger { get; init; } = static (_, assembly) => CommandWindowLoggerProvider.Logger(assembly);
    public Seq<PlugInReference> PlugIns { get; init; }
    public Option<string> ApplicationName { get; init; }
    public bool ReplaceBootSplash { get; init; }
    public IO<SkinSplash> Splash { get; init; } = SkinSplash.Progress;
    public Option<IO<Control>> About { get; init; }
    public Option<FolderPath> TemplateFolder { get; init; }
    public IO<Seq<FilePath>> Recent { get; init; } = IO.lift(static () => toSeq(FileSettings.RecentlyOpenedFiles()).Choose(static path => FilePath.From(path).ToOption()).Strict()).OnMainThread;
    public IO<Unit> MainFrameCreated { get; init; } = unitIO;
    public IO<Unit> LicenseChecked { get; init; } = unitIO;
    public IO<Unit> CommandsRegistered { get; init; } = unitIO;
    public Func<SkinLoad, IO<Unit>> Loading { get; init; } = static _ => unitIO;
    public Option<IO<Unit>> ChooseTemplate { get; init; }
    public Option<IO<Unit>> ChooseRecent { get; init; }
    public Option<HelpTopic> Help { get; init; }
}

public sealed class SkinBody {
    private readonly Atom<SkinLoad> _load = Atom<SkinLoad>(new SkinLoad.Starting());
    private readonly Ref<Option<Owned<(Form Window, SkinSplash Splash)>>> _splash = Ref(Option<Owned<(Form Window, SkinSplash Splash)>>.None);
    private readonly Assembly _assembly;
    private readonly SkinDefinition _definition;
    private readonly SkinMembers _members;
    private readonly Lazy<Fin<HostSession>> _started;

    public string ApplicationName { get; }

    internal SkinBody(Skin host, Assembly assembly, SkinDefinition definition, SkinMembers members) {
        (_assembly, _definition, _members) = (assembly, definition, members);
        ApplicationName = definition.ApplicationName
            .IfNone(() => assembly.GetCustomAttribute<AssemblyTitleAttribute>()?.Title ?? assembly.GetName().Name ?? assembly.ManifestModule.Name);
        _started = new(() => SessionLogger.Open(host, assembly, definition.Logger(host, assembly), owner => HostLifecycle.Closing.Within(_ => owner.Close)));
    }

    private Fin<T> Run<T>(IO<T> work, [CallerMemberName] string operation = "") => _started.Value.Bind(owner => owner.Run(work, operation));

    // --- [ICONS]

    public System.Drawing.Bitmap? MainRhinoIcon
        => OperatingSystem.IsWindows()
            ? Session.Run(IconResource.PlugIn(_assembly).Traverse(static art => IconSlot.ApplicationIcon.Square.Bind(pixels => Icons.Raster(art, pixels))).As())
                .IfFail(Option<System.Drawing.Bitmap>.None).ValueUnsafe()
            : null;

    [SupportedOSPlatform("macos")]
    private IO<Unit> ApplicationIcon
        => IconResource.PlugIn(_assembly).Traverse(static art => Icons.Frames(art, IconSlot.ApplicationIcon).Bind(icon => IO.lift(() => {
            using NSData data = NSData.FromArray(icon.GetFrame(scale: 1).Bitmap.ToByteArray(ImageFormat.Png));
            using NSImage image = new(data);
            NSApplication.SharedApplication.ApplicationIconImage = image;
        }))).As().Map(unit).OnMainThread;

    // --- [LOADS]

    public void OnBeginLoadAtStartPlugIns(int expectedCount)
        => ignore(Run(Advanced(_ => new SkinLoad.Loading(expectedCount, None, Ended: 0))
            >> InstalledPlugIns.Load(_definition.PlugIns)));

    public void OnBeginLoadPlugIn(string description) => Loading(current => current with { Current = Some(description) });

    public void OnEndLoadPlugIn() => Loading(static current => current with { Current = None, Ended = current.Ended + 1 });

    private void Loading(Func<SkinLoad.Loading, SkinLoad> change)
        => ignore(Run(Advanced(current => current is SkinLoad.Loading loading ? change(loading) : current)));

    public void OnEndLoadAtStartPlugIns() => ignore(Run(Advanced(static _ => new SkinLoad.Ready())));

    private IO<Unit> Advanced(Func<SkinLoad, SkinLoad> transition)
        => (from current in _load.ValueIO
            let next = transition(current)
            from advanced in when(current != next,
                from written in _load.SwapIO(_ => next)
                from loading in _definition.Loading(next)
                from progress in when(_members.HasBootSplash(),
                    IO.lift(() => next.Percent.Filter(percent => current.Percent != Some(percent)).Iter(_members.SetBootSplashProgress))).As()
                from shown in _splash.Value.Traverse(owned => owned.Value.Splash.Advanced(next) >> Placed(owned.Value.Window)).As()
                select unit).As()
            select unit).OnMainThread;

    // --- [HOOKS]

    public void OnMainFrameWindowCreated()
        => ignore(Run((OperatingSystem.IsMacOS() ? ApplicationIcon : unitIO).Ensuring(_definition.MainFrameCreated.OnMainThread)));

    public void OnLicenseCheckCompleted() => ignore(Run(_definition.LicenseChecked.OnMainThread));

    public void OnBuiltInCommandsRegistered() => ignore(Run(_definition.CommandsRegistered.OnMainThread));

    // --- [SPLASH]

    public void ShowSplash()
        => ignore(Run(IO.lift(() => Application.Instance is not null && _splash.Value.IsNone && (_definition.ReplaceBootSplash || !_members.HasBootSplash()))
            .Bind(needed => when(needed,
                Scopes.Replace(_splash, Splashed).Scoped().Bind(_ => IO.lift(_members.DismissBootSplash))).As()).OnMainThread));

    public void HideSplash() => ignore(Run(Scopes.Clear(_splash).Scoped().OnMainThread));

    private IO<(Form Window, SkinSplash Splash)> Splashed
        => from splash in _definition.Splash
           from started in _load.ValueIO.Bind(splash.Advanced)
           from content in Framed(splash.Content)
           from window in use(() => new Form {
               Title = ApplicationName, WindowStyle = WindowStyle.None, Resizable = false, Minimizable = false, Maximizable = false, ShowInTaskbar = false, Topmost = true,
               Content = content,
           }, static form => IO.lift(form.Close).Ensuring(Detached(form)).OnMainThread)
           from styled in IO.lift(window.UseRhinoStyle)
           from placed in Placed(window)
           from shown in IO.lift(window.Show)
           select (window, splash);

    private static IO<Unit> Detached(Window window) => IO.lift(() => ignore(window.Content = null)).Ensuring(IO.lift(window.Dispose)).OnMainThread;

    // --- [DIALOGS]

    public void ShowHelp()
        => ignore(Run(_definition.Help.Match(
            Some: static topic => topic.Show,
            None: () => (from about in _definition.About.IfNone(static () => use(static Control () => new Label { Text = LocalText.Of("Rhino {0}", RhinoApp.Version).Local }))
                         from content in Framed(about)
                         from dialog in use(() => new Dialog { Title = ApplicationName, Resizable = false, Content = content }, static dialog => Detached(dialog))
                         from styled in IO.lift(dialog.UseRhinoStyle)
                         from shown in IO.lift(() => dialog.ShowModal(RhinoEtoApp.MainWindow))
                         select unit).Bracket()).OnMainThread));

    public void ShowChooseTemplate()
        => ignore(Run(Chosen(_definition.ChooseTemplate.IfNone(() =>
            from folder in _definition.TemplateFolder.Match(Some: static held => IO.pure(Some(held)), None: static () => AppSettings.TemplateFolder.Read)
            from path in new ValueDialog<FilePath>(LocalText.Of("New from Template"), new ValueKind<FilePath>.File(
                new FileRules(FileChoice.Open) { Kinds = [(LocalText.Of("Rhino Templates").Local, Seq(".3dm"))] },
                static path => Some(path), static paths => paths.Head.ToFin(Errors.Cancelled)) { InitialFolder = folder }).Ask()
            from available in IO.lift(() => Fault.Unless(File.Exists(path.To()), RhinoReason.Missing, path))
            from opened in IO.lift(() => Conversions.Required(_members.OpenNewDocument(path.To()), subject: path))
            select unit))));

    public void ShowChooseRecent()
        => ignore(_started.Value.Map(owner => owner.StartAsync(Chosen(_definition.ChooseRecent.IfNone(() =>
            from recent in _definition.Recent
            from chosen in new ValueDialog<FilePath>(LocalText.Of("Open Recent"), new ValueKind<FilePath>.Choice(recent)) {
                Message = Some(LocalText.Of("Choose a file to open")),
            }.Ask()
            from opened in new DocumentSource.Window(chosen).Use(static _ => unitIO)
            select unit)))));

    private static IO<Unit> Chosen(IO<Unit> choice) => choice.OnMainThread | @catch(Errors.Cancelled, unitIO);

    // --- [LAYOUT]

    private IO<Control> Framed(Control detail)
        => from mark in IconResource.PlugIn(_assembly).Traverse(static art => Icons.Frames(art, IconSlot.Splash)
               .Bind(static frames => use(() => new ImageView { Image = frames }))).As()
           from heading in use(() => new Label { Text = ApplicationName, Font = SystemFonts.Bold(1.5f * SystemFonts.Default().Size), TextAlignment = TextAlignment.Center })
           from content in use(() => new StackLayout([.. mark.Map(static image => new StackLayoutItem(image)).ToSeq(), new StackLayoutItem(heading), new StackLayoutItem(detail, HorizontalAlignment.Stretch)]) {
               HorizontalContentAlignment = HorizontalAlignment.Center, Padding = 24, Spacing = 16,
           })
           select (Control)content;

    private static IO<Unit> Placed(Window window)
        => IO.lift(() => {
            Size size = Size.Max(window.ClientSize, Size.Ceiling(window.Content.GetPreferredSize()));
            if (window.ClientSize != size || !window.Visible) {
                window.ClientSize = size;
                window.Location = Round((window.Screen ?? Screen.PrimaryScreen).WorkingArea.Center - (SizeF)window.Size / 2f);
            }
        });
}
