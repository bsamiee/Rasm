using System.ComponentModel;
using System.Globalization;
using Eto;
using Eto.Drawing;
using Eto.Forms;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.UI;
using Rhino.UI.Controls;
using Rhino.UI.Forms;
using UUIDNext;

namespace Rasm.RhinoCommon.UI.Views;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record HostView {
    public sealed record Panel : HostView {
        public PanelType Kind { get; init; } = PanelType.PerDoc;
        public DockPlacement Placement { get; init; } = new DockPlacement.Last();
        public Option<Size> MinimumSize { get; init; }
        public Func<RhinoDoc, bool, IO<Unit>> Closing { get; init; } = static (_, _) => unitIO;

        public HostPanel Host => new(Id) { Kind = Kind, Placement = Placement };

        public CommandDefinition Command
            => new(Presentation.Name, run => run.Mode switch {
                RunMode.Scripted => Floated(run.Document, Some(Panels.FloatPanelMode.Toggle)),
                RunMode.Interactive => Host.Present(Panels.FloatPanelMode.Toggle, Some(run.Document)),
            }) {
                Help = _ => Help,
            };

        public IO<Unit> Floated(RhinoDoc doc, Option<Panels.FloatPanelMode> unanswered)
            => Prompt.Of(
                    Presentation.Caption,
                    new ValueRequest<Panels.FloatPanelMode>(new Domain<Panels.FloatPanelMode>.Offered(toSeq(Enum.GetValues<Panels.FloatPanelMode>()))),
                    static mode => IO.pure(Some(mode)))
                .OnEnter(IO.pure(unanswered))
                .Ask(doc)
                .Bind(mode => mode.Traverse(chosen => Host.Present(chosen, Some(doc))).As().Map(static _ => unit));
    }

    public sealed record Window : HostView {
        public Func<Form.IHandler> Handler { get; init; } = static () => Platform.Instance.Create<Form.IHandler>();
        public Option<Action<Form>> Configure { get; init; }
    }

    public sealed record Dialog : HostView {
        public required CommitMode Commit { get; init; }
        public Option<Action<CommandDialog>> Configure { get; init; }
        public Option<Preference<bool>> Suppression { get; init; }
        public Option<Redraw> Redraw { get; init; }
    }

    public sealed record Popover : HostView {
        public PopoverPosition Position { get; init; } = PopoverPosition.Bottom;
        public PopoverBehavior Behavior { get; init; } = PopoverBehavior.Transient;

        public IO<Unit> At(Control owner, Option<RectangleF> frame) => Windows.Popped(this, owner, frame);
    }

    public sealed record Section : HostView {
        public Seq<CommandItem<IO<Unit>>> Actions { get; init; }

        [Description("Section for a holder of Rhino's, such as its render settings. The scope is read from the section once it shows. None on a platform the view leaves out")]
        public Option<EtoCollapsibleSection> Built(Func<EtoCollapsibleSection, IO<RowScope>> scope)
            => Presentation.Platforms.IsCurrent ? Some<EtoCollapsibleSection>(new DefinedSection(this, scope)) : None;
    }

    public sealed record Page : HostView {
        public OptionsDialogPage.PageType Kind { get; init; }

        [Description("On Windows a change shows at once and Cancel takes it back. A Mac's settings have no Cancel, so there it stays")]
        public CommitMode Commit { get; init; } = OperatingSystem.IsMacOS() ? CommitMode.Immediate : CommitMode.Revertible;

        public bool NavigationBold { get; init; }
        public Option<System.Drawing.Color> NavigationColor { get; init; }
        public Seq<Page> SubPages { get; init; }

        [Description("Page with its subpages for a dialog of Rhino's. None on a platform the view leaves out, or while its Visible rule hides it")]
        public IO<Option<OptionsDialogPage>> Built(Option<RhinoDoc> document)
            => (Presentation.Platforms.IsCurrent ? Condition.Applies(Visible, new RowScope(Identity, document)) : IO.pure(value: false)).Bind(shown => shown
                ? SubPages.ChooseM(page => page.Built(document)).Map(children => {
                    DefinedOptionsPage built = new(this, document);
                    built.Children.AddRange(children);
                    return Some<OptionsDialogPage>(built);
                })
                : IO.pure(Option<OptionsDialogPage>.None)).OnMainThread;
    }

    public sealed record PropertiesPage : HostView {
        public PropertyPageType PageType { get; init; } = PropertyPageType.Custom;
        public ObjectType SupportedTypes { get; init; } = ObjectType.AnyObject;
        public bool AllObjectsMustBeSupported { get; init; }
        public bool SupportsSubObjects { get; init; }

        [Description("Kinds of viewport a page of type View shows for. None stands for every kind")]
        public Seq<ViewportType> ViewportTypes { get; init; }

        public int Index { get; init; } = -1;
    }

    public required Type Identity { get; init; }
    public required CommandPresentation Presentation { get; init; }
    public Option<string> Help { get; init; }
    public Option<Condition<RowScope>> Enabled { get; init; }
    public Option<Condition<RowScope>> Visible { get; init; }
    public Seq<Func<RowScope, IO<Mounted>>> Children { get; init; }

    public Guid Id => IdOf(Identity);

    public LocalizeStringPair Title => LocalText.Of(Presentation.Caption);

    public string HelpUrl => Conversions.Unset(ViewCatalog.Topic(Help));

    public IO<Unit> ShowHelp => ViewCatalog.Topic(Help).Traverse(static topic => Calls.Accepted(() => RhinoHelp.Show(topic)).OnMainThread).As().Map(static _ => unit);

    public IO<Mounted> Open(Option<RhinoDoc> document) => Open(new RowScope(Identity, document));

    public IO<Mounted> Open(RowScope scope)
        => from stacked in HostedView.Stacked(Children, scope)
           let rules = Visible.ToSeq() + Enabled.ToSeq()
           let evaluated = Evaluated(scope, stacked.Content)
           from applied in rules.IsEmpty ? unitIO : evaluated
           select rules.IsEmpty ? stacked : stacked with {
               Listen = stacked.Listen >> Monoid.combine(rules.Map(rule => rule.Changed(scope))).Within(_ => evaluated),
               Reread = stacked.Reread >> evaluated,
           };

    internal static Guid IdOf(Type identity)
        => Conversions.Identified(identity).IfFail(_ => Uuid.NewNameBased(Session.Product.IfFail(static _ => Guid.Empty), identity.FullName ?? identity.Name));

    private IO<Unit> Evaluated(RowScope scope, Control content)
        => from shows in Condition.Applies(Visible, scope)
           from enables in Condition.Applies(Enabled, scope)
           from applied in IO.lift(() => {
               (content.Visible, content.Enabled) = (shows, enables);
           }).OnMainThread
           select unit;

    public IO<Unit> Show(RhinoDoc doc)
        => (this switch {
            Panel panel => panel.Host.Present(Panels.FloatPanelMode.Show, Some(doc)),
            Window window => HostedWindow.Present(window, doc),
            Dialog dialog => Windows.Asked(dialog, doc),
            Popover popover => Calls.Of(() => RhinoEtoApp.MainWindowForDocument(doc)).Bind(owner =>
                Windows.Popped(popover, owner, Some(new RectangleF(owner.PointFromScreen(Mouse.Position), SizeF.Empty)), Some(doc))),
            Page page => IO.lift(() => MacroStep.Word(page.Presentation.Name)).Bind(step => new Macro(page.Kind switch {
                OptionsDialogPage.PageType.Options => "OptionsPage",
                OptionsDialogPage.PageType.DocumentProperties => "DocumentPropertiesPage",
            }, [step]).Run(doc)),
            PropertiesPage => new HostPanel(PanelIds.ObjectProperties).Show(doc),
            Section => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, Identity)),
        }).OnMainThread;
}

public sealed record Mounted(Control Content) {
    public bool Fills { get; init; }
    public IO<Unit> Listen { get; init; } = unitIO;
    public IO<Unit> Reread { get; init; } = unitIO;
    public IO<Unit> Reset { get; init; } = unitIO;
    public HostEvent<Unit> Edited { get; init; } = HostEvent.Empty<Unit>();
    public Func<RhinoDoc, IO<Unit>> Scripted { get; init; } = static _ => unitIO;

    public IO<Mounted> Styled => IO.lift(Content.UseRhinoStyle).Map(_ => this).OnMainThread;

    internal static Mounted Joined(Control stack, Seq<Mounted> parts)
        => new(stack) {
            Fills = parts.Exists(static part => part.Fills),
            Listen = parts.IterM(static part => part.Listen),
            Reread = parts.IterM(static part => part.Reread),
            Reset = parts.IterM(static part => part.Reset),
            Edited = Monoid.combine(parts.Map(static part => part.Edited)),
            Scripted = doc => parts.IterM(part => part.Scripted(doc)),
        };
}

public enum CommitMode { Immediate, Revertible, Deferred }

public sealed record RowScope(Type Identity, Option<RhinoDoc> Document) {
    public CommitMode Mode { get; init; }

    [Description("Edits a dialog or a page still holds, for its OK, Apply and Cancel")]
    public Settlements Held { get; init; } = new();

    public IO<Seq<RhinoObject>> Objects { get; init; } = IO.pure(Seq<RhinoObject>());
    public IO<SelectionSet> Selected { get; init; } = IO.pure(SelectionSet.Empty);
    public IO<Option<RhinoViewport>> Viewport { get; init; } = IO.pure(Option<RhinoViewport>.None);
    public Option<IO<Seq<RenderContent>>> Contents { get; init; }
    public Func<IO<Unit>, IO<Unit>> Modify { get; init; } = static edit => edit;

    public IO<RhinoDoc> DocumentIO => IO.lift(() => Conversions.Required(Document, subject: Identity));

    public Fin<SettingsNode> Settings => SettingsNode.Current.Map(node => node.Child(HostView.IdOf(Identity).ToString("D", CultureInfo.InvariantCulture)));

    public IO<StateSource<T>> Over<T>(StateSource<T> source) where T : notnull
        => Mode switch {
            CommitMode.Deferred => Held.Opened(source.Deferred()),
            CommitMode.Revertible => Held.Opened(source.Revertible()),
            CommitMode.Immediate => IO.pure(source),
        };
}

internal sealed class HostedView(Panel frame, Func<IO<Mounted>> mount) : IDisposable {
    private readonly Ref<Option<Owned<Mounted>>> _mounted = Ref(Option<Owned<Mounted>>.None);
    private readonly Ref<Option<Owned<Unit>>> _listening = Ref(Option<Owned<Unit>>.None);
    private bool _disposed;

    internal EnvIO Scope { get; } = EnvIO.New(token: CancellationToken.None);

    internal Option<Mounted> Current => _mounted.Value.Map(static held => held.Value);

    // --- [MOUNTING]

    internal IO<Mounted> Mounting
        => IO.lift(() => Fault.Unless(!_disposed, RhinoReason.Unavailable, frame))
            .Bind(_ => Current.Match(
                Some: IO.pure,
                None: () => Scopes.Replace(_mounted, mount()).Bind(made => IO.lift(() => frame.Content = made.Content).Map(_ => made)
                    .Ensuring(result => result.IsFail ? Cleared : unitIO))))
            .OnMainThread.Scoped(Scope);

    internal static IO<Mounted> Stacked(Seq<Func<RowScope, IO<Mounted>>> children, RowScope scope)
        => children.MapM(child => child(scope)).Bind(static parts => parts switch {
            [{ Fills: true } single] => IO.pure(single),
            _ => from stack in use(static () => new RhinoNestedStackLayout(RhinoLayout.SpacingType.Panel) { HorizontalContentAlignment = HorizontalAlignment.Stretch })
                 from placed in IO.lift(() => parts.Iter(part => stack.Items.Add(new StackLayoutItem(part.Content, part.Fills))))
                 let joined = Mounted.Joined(stack, parts)
                 from mounted in joined.Fills ? IO.pure(joined) : use(() => new RhinoScrollableDialogPanel { Content = stack }).Map(scroll => joined with { Content = scroll })
                 select mounted,
        });

    internal static Result Scripted(HostView view, RowScope scope)
        => Session.Run((
                from doc in scope.DocumentIO
                from mounted in view.Open(scope)
                from asked in mounted.Scripted(doc)
                select unit).OnMainThread.Bracket())
            .ToResult()
            .IfFail(Result.Failure);

    // --- [VISIBILITY]

    internal IO<Unit> Showing(bool visible)
        => IO.lift(() => {
            bool resume = Current.IsSome;
            return _disposed ? unitIO : Toggled(_listening, visible, Mounting.Bind(made => made.Listen >> when(resume, made.Reread).As()));
        }).Flatten().OnMainThread.Scoped(Scope);

    internal IO<Unit> Reopened => IO.lift(() => _listening.Value.IsSome).Bind(visible => Cleared >> when(visible, Showing(visible: true)).As());

    internal Unit Reread() => _listening.Value.Iter(_ => ignore(Run(static made => made.Reread)));

    internal bool Run(Func<Mounted, IO<Unit>> step) => Session.Run(Current.Traverse(step).As()).IsSucc;

    private static IO<Unit> Toggled(Ref<Option<Owned<Unit>>> held, bool shown, IO<Unit> acquire)
        => IO.lift(() => (shown, held.Value.IsSome) switch {
            (true, false) => Scopes.Replace(held, acquire),
            (false, true) => Scopes.Clear(held),
            _ => unitIO,
        }).Flatten();

    internal static IO<Unit> Loaded(Control control, IO<Unit> listen)
        => from scope in IO.env
           from held in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           let edges = HostEvent.Of<EventArgs>(h => control.LoadComplete += h, h => control.LoadComplete -= h).Choose(static _ => Some(value: true))
               + HostEvent.Of<EventArgs>(h => control.UnLoad += h, h => control.UnLoad -= h).Choose(static _ => Some(value: false))
           from subscribed in edges.Within(shown => Toggled(held, shown, listen).OnMainThread.Scoped(scope))
           from loaded in IO.lift(() => control.Loaded)
           from current in Toggled(held, loaded, listen)
           select unit;

    // --- [CLEANUP]

    internal IO<Unit> Cleared
        => Scopes.Clear(_listening)
            .Ensuring(IO.lift(() => { frame.Content = null; }).Ensuring(Scopes.Clear(_mounted)))
            .OnMainThread.Scoped(Scope);

    public void Dispose()
        => ignore(IO.lift(() => _disposed).Bind(disposed => unless(disposed,
            IO.lift(() => { _disposed = true; }) >> Cleared.Ensuring(IO.lift(Scope.Dispose))).As()).OnMainThread.RunSafe().IfFail(static error => Session.Failed(error)));
}

public class HostFrame : Panel {
    public HostFrame(Func<IO<Mounted>> mount) => Hosted = new HostedView(this, mount);

    public HostFrame(Func<HostFrame, IO<Mounted>> mount) => Hosted = new HostedView(this, () => mount(this));

    internal HostedView Hosted { get; }

    protected IO<Unit> Showing(bool visible) => Hosted.Showing(visible);

    protected Unit Reread() => Hosted.Reread();

    protected override void OnPreLoad(EventArgs e) {
        base.OnPreLoad(e);
        ignore(Session.Run(Hosted.Mounting));
    }

    protected override void Dispose(bool disposing) {
        Conversions.Present(disposing, Hosted).Iter(static held => held.Dispose());
        base.Dispose(disposing);
    }
}

internal sealed class PageFrame(Func<IO<Mounted>> mount) : IDisposable {
    private readonly Lazy<HostFrame> _frame = new(() => new HostFrame(() => mount().Bind(static mounted => mounted.Styled)));

    internal HostFrame Control => _frame.Value;

    private Option<HostFrame> Opened => _frame.IsValueCreated ? Some(Control) : None;

    internal bool Activated(bool active) => Session.Run((active ? Some(Control) : Opened).Traverse(frame => frame.Hosted.Showing(active)).As()).IsSucc;

    internal Unit Reread() => Opened.Iter(static frame => frame.Hosted.Reread());

    internal bool Run(Func<Mounted, IO<Unit>> step) => Opened.ForAll(frame => frame.Hosted.Run(step));

    public void Dispose() => Opened.Iter(static frame => frame.Dispose());
}
