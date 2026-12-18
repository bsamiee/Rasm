using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using AppKit;
using Eto.Drawing;
using Eto.Forms;
using Foundation;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Traversals;
using Rasm.UI;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Eto;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns;

// --- [MODELS] --------------------------------------------------------------------------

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

    internal Progress Progress
        => this switch {
            Starting => new Progress.Waiting(),
            Loading => new Progress.Running(Work),
            Ready => new Progress.Done(),
        };

    internal string Status
        => (this switch {
            Starting => LocalText.Of("Starting"),
            Loading { Current: var current } => current.Match(Some: static plugIn => LocalText.Of("Loading {0}", plugIn), None: static () => LocalText.Of("Loading plug-ins")),
            Ready => LocalText.Of("Preparing viewports"),
        }).Local;
}

public sealed record SkinMembers(Func<bool> HasBootSplash, Action DismissBootSplash, Action<int> SetBootSplashProgress, Func<string, RhinoDoc?> OpenNewDocument);

public sealed record SkinDefinition {
    public required TimeProvider Clock { get; init; }
    public Seq<PlugInReference> PlugIns { get; init; }
    public Option<string> ApplicationName { get; init; }
    public bool ReplaceBootSplash { get; init; }
    public Func<SkinLoad, View> Splash { get; init; }
        = static load => new View.Flex(PhysicalAxis.Vertical, new View.Text(new Span(load.Status)), new ProgressIndicator(load.Progress));
    public Option<View> About { get; init; }
    public Option<FolderPath> TemplateFolder { get; init; }
    public IO<Seq<FilePath>> Recent { get; init; } = IO.lift(static () => toSeq(FileSettings.RecentlyOpenedFiles()).Choose(static path => FilePath.From(path).ToOption()).Strict()).OnMainThread;
    public IO<Unit> MainFrameCreated { get; init; } = IO.pure(unit);
    public IO<Unit> LicenseChecked { get; init; } = IO.pure(unit);
    public IO<Unit> CommandsRegistered { get; init; } = IO.pure(unit);
    public Func<SkinLoad, IO<Unit>> Loading { get; init; } = static _ => IO.pure(unit);
    public Option<IO<Unit>> ChooseTemplate { get; init; }
    public Option<IO<Unit>> ChooseRecent { get; init; }
    public Option<HelpTopic> Help { get; init; }
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class SkinBody {

    // --- [STATE]

    private readonly StateSource<SkinLoad> _load = StateSource.Held<SkinLoad>(new SkinLoad.Starting());
    private readonly Ref<Option<Owned<(Eto.Forms.Form Window, InterfaceControl Content)>>> _splash = Ref(Option<Owned<(Eto.Forms.Form Window, InterfaceControl Content)>>.None);
    private readonly Assembly _assembly;
    private readonly SkinDefinition _definition;
    private readonly SkinMembers _members;
    private readonly Lazy<Fin<Unit>> _started;

    internal SkinBody(Skin host, Assembly assembly, SkinDefinition definition, SkinMembers members) {
        (_assembly, _definition, _members) = (assembly, definition, members);
        ApplicationName = definition.ApplicationName
            .IfNone(() => assembly.GetCustomAttribute<AssemblyTitleAttribute>()?.Title ?? assembly.GetName().Name ?? assembly.ManifestModule.Name);
        _started = new(() => Session.Run(
                Telemetry.Bind(host, assembly, [])
                >> HostEvent.Of<EventHandler, EventArgs>(
                    static handler => RhinoApp.Closing += handler,
                    static handler => RhinoApp.Closing -= handler,
                    static deliver => (_, args) => deliver(args))
                    .Within(static _ => Session.Close)
                    .Scoped(),
                $"{nameof(Skin)}.{nameof(Session.Bind)}"));
    }

    // --- [IDENTITY]

    public string ApplicationName { get; }

    public System.Drawing.Bitmap? MainRhinoIcon
        => OperatingSystem.IsWindows()
            ? Session.Run(IconResource.PlugIn(_assembly).Traverse(static art => IconSlot.ApplicationIcon.Square.Bind(pixels => Icons.Raster(art, pixels))).As())
                .IfFail(Option<System.Drawing.Bitmap>.None).ValueUnsafe()
            : null;

    private Fin<T> Run<T>(IO<T> work, [CallerMemberName] string operation = "") => _started.Value.Bind(_ => Session.Run(work, operation));

    // --- [LOADS]

    public void OnBeginLoadAtStartPlugIns(int expectedCount)
        => ignore(Run(Advanced(_ => new SkinLoad.Loading(expectedCount, None, Ended: 0))
            >> toSeq(_definition.PlugIns.Distinct()).MapM(static plugIn => InstalledPlugIns.Load(plugIn, new LoadOptions())).Map(unit)));

    public void OnBeginLoadPlugIn(string description)
        => ignore(Run(Advanced(current => current switch {
            SkinLoad.Loading loading => loading with { Current = Some(description) },
            SkinLoad.Starting or SkinLoad.Ready => current,
        })));

    public void OnEndLoadPlugIn()
        => ignore(Run(Advanced(static current => current switch {
            SkinLoad.Loading loading => loading with { Current = None, Ended = loading.Ended + 1 },
            SkinLoad.Starting or SkinLoad.Ready => current,
        })));

    public void OnEndLoadAtStartPlugIns() => ignore(Run(Advanced(static _ => new SkinLoad.Ready())));

    private IO<Unit> Advanced(Func<SkinLoad, SkinLoad> transition)
        => (from rows in _load.Read
            from current in IO.lift(Conversions.Required(rows.Head, subject: typeof(SkinLoad)))
            let next = transition(current)
            from advanced in when(current != next,
                from written in _load.Write(new Commit<SkinLoad>(nameof(SkinLoad), _ => next))
                from loading in _definition.Loading(next)
                from progress in when(_members.HasBootSplash(),
                    IO.lift(() => next.Percent.Filter(percent => current.Percent != Some(percent)).Iter(_members.SetBootSplashProgress))).As()
                from placed in _splash.Value.Traverse(static owned => Placed(owned.Value.Window, owned.Value.Content)).As()
                select unit).As()
            select unit).OnMainThread;

    // --- [HOOKS]

    public void OnMainFrameWindowCreated()
        => ignore(Run((OperatingSystem.IsMacOS() ? ApplicationIcon : unitIO).Ensuring(_definition.MainFrameCreated.OnMainThread)));

    public void OnLicenseCheckCompleted() => ignore(Run(_definition.LicenseChecked.OnMainThread));

    public void OnBuiltInCommandsRegistered() => ignore(Run(_definition.CommandsRegistered.OnMainThread));

    [SupportedOSPlatform("macos")]
    private IO<Unit> ApplicationIcon
        => IconResource.PlugIn(_assembly).Traverse(static art => Icons.Frames(art, IconSlot.ApplicationIcon).Bind(icon => IO.lift(() => {
            using NSData data = NSData.FromArray(icon.GetFrame(scale: 1).Bitmap.ToByteArray(ImageFormat.Png));
            using NSImage image = new(data);
            NSApplication.SharedApplication.ApplicationIconImage = image;
        }))).As().Map(unit).OnMainThread;

    // --- [SPLASH]

    public void ShowSplash()
        => ignore(Run(IO.lift(() => Application.Instance is not null && _splash.Value.IsNone && (_definition.ReplaceBootSplash || !_members.HasBootSplash()))
            .Bind(needed => when(needed,
                Scopes.Replace(_splash, Splashed).Scoped().Bind(_ => IO.lift(_members.DismissBootSplash))).As()).OnMainThread));

    public void HideSplash() => ignore(Run(Scopes.Clear(_splash).Scoped().OnMainThread));

    private IO<(Eto.Forms.Form Window, InterfaceControl Content)> Splashed
        => from content in Shown(load => Framed(_definition.Splash(load)))
           from window in use(() => new Eto.Forms.Form {
               Title = ApplicationName, WindowStyle = WindowStyle.None, Resizable = false, Minimizable = false, Maximizable = false, ShowInTaskbar = false, Topmost = true,
               Content = content,
           }, static form => IO.lift(form.Close).Ensuring(Detached(form)).OnMainThread)
           from styled in IO.lift(window.UseRhinoStyle)
           from placed in Placed(window, content)
           from shown in IO.lift(window.Show)
           select (window, content);

    private static IO<Unit> Detached(Window window) => IO.lift(() => ignore(window.Content = null)).Ensuring(IO.lift(window.Dispose)).OnMainThread;

    // --- [HELP]

    public void ShowHelp()
        => ignore(Run(_definition.Help.Match(
            Some: static topic => topic.Show,
            None: () => (from content in Shown(_ => Framed(_definition.About.IfNone(() => new View.Text(new Span(LocalText.Of("Rhino {0}", RhinoApp.Version).Local)))))
                         from dialog in use(() => new Dialog { Title = ApplicationName, Resizable = false, Content = content }, static dialog => Detached(dialog))
                         from styled in IO.lift(dialog.UseRhinoStyle)
                         from shown in IO.lift(() => dialog.ShowModal(RhinoEtoApp.MainWindow))
                         select unit).Bracket()).OnMainThread));

    // --- [DOCUMENTS]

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
        => ignore(_started.Value.Map(_ => Session.StartAsync(Chosen(_definition.ChooseRecent.IfNone(() =>
            from recent in _definition.Recent
            from chosen in new ValueDialog<FilePath>(LocalText.Of("Open Recent"), new ValueKind<FilePath>.Choice(recent)) {
                Message = Some(LocalText.Of("Choose a file to open")),
            }.Ask()
            from opened in new DocumentSource.Window(chosen).Use(static _ => IO.pure(unit))
            select unit)))));

    private static IO<Unit> Chosen(IO<Unit> choice) => choice.OnMainThread | @catch(Errors.Cancelled, unitIO);

    // --- [LAYOUT]

    private View.Flex Framed(View detail)
        => new(
            PhysicalAxis.Vertical,
            [
                .. Rasm.UI.Media.Icon.Embedded(_assembly, IconResource.Mark).ToOption().Map(static mark => (View)new View.Glyph(mark)).ToSeq(),
                new View.Text(new Span(ApplicationName)) { Role = TypeRole.Heading },
                detail,
            ]) { Align = UnitPoint.Center };

    private IO<InterfaceControl> Shown(Func<SkinLoad, View> view)
        => from control in use(() => new InterfaceControl(_definition.Clock))
           from appearance in control.Host.Hosted.Appearance
           from store in use(Store.Open(_load, appearance.Format))
           from session in control.Show(
               store,
               StateSource.Held(new SessionLayout(new Key.Named(nameof(SkinBody)))),
               new Interface<SkinLoad>(new Tool<SkinLoad>(nameof(SkinBody), new Group<SkinLoad>(Row.Show(nameof(SkinBody), view)))))
           select control;

    private static IO<Unit> Placed(Window window, Control content)
        => IO.lift(() => {
            Size size = Size.Max(window.ClientSize, Size.Ceiling(content.GetPreferredSize()));
            if (window.ClientSize != size || !window.Visible) {
                window.ClientSize = size;
                window.Location = Eto.Drawing.Point.Round((window.Screen ?? Screen.PrimaryScreen).WorkingArea.Center - (SizeF)window.Size / 2f);
            }
        });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static partial class PlugInShell {
    public static SkinBody Skin<TDefinition>(Skin host, SkinMembers members) where TDefinition : IDefined<SkinDefinition> => new(host, typeof(TDefinition).Assembly, TDefinition.Definition, members);
}
