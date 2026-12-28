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

[ValueObject<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class HelpTopic {
    public IO<Unit> Show => Calls.Accepted(() => RhinoHelp.Show(_value)).OnMainThread;

    internal static Option<HelpTopic> Of(Option<HelpTopic> declared) => declared || ViewCatalog.Current.ToOption().Bind(static catalog => catalog.Help);

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => (value, validationError) = value.TrimOrNullify() switch {
            { } trimmed => (trimmed, default(Fault<RhinoReason>)),
            null => (value, Fault.Of(RhinoReason.Invalid, value)),
        };
}

public closed record HostView {
    public sealed record Panel : HostView {
        public PanelType Kind { get; init; } = PanelType.PerDoc;
        public DockPlacement Placement { get; init; } = new DockPlacement.Last();
        public Option<Size> MinimumSize { get; init; }
        public Func<RhinoDoc, PanelClose, IO<Unit>> Closing { get; init; } = static (_, _) => unitIO;

        public HostPanel Host => new(Id) { Kind = Kind, Placement = Placement };

        public CommandDefinition Command
            => new(Presentation.Name, run => run.Mode switch {
                RunMode.Scripted => Floated(run.Document, Some(Panels.FloatPanelMode.Toggle)),
                RunMode.Interactive => Show(run.Document, Panels.FloatPanelMode.Toggle),
            }) {
                Help = _ => Help,
            };

        public IO<Unit> Floated(RhinoDoc doc, Option<Panels.FloatPanelMode> unanswered)
            => (Prompt.Of(
                    Presentation.Caption,
                    new ValueRequest<Panels.FloatPanelMode>(new Domain<Panels.FloatPanelMode>.Offered(toSeq(Enum.GetValues<Panels.FloatPanelMode>()))),
                    static entered => IO.pure(Some(entered.Value))) with {
                Accepts = new() { Nothing = new NothingEntry<Option<Panels.FloatPanelMode>>(None, IO.pure(unanswered)) },
            })
                .Ask(doc)
                .Bind(mode => mode.Traverse(chosen => Show(doc, chosen)).As().Map(static _ => unit));

        public IO<Unit> Show(Panels.FloatPanelMode mode) => Host.Present(mode);

        public IO<Unit> Show(RhinoDoc doc, Panels.FloatPanelMode mode) => Host.Present(mode, Some(doc));
    }

    public sealed record Window : HostView {
        public Func<Form.IHandler> Handler { get; init; } = static () => Platform.Instance.Create<Form.IHandler>();
        public Option<Action<Form>> Configure { get; init; }
    }

    public sealed record Dialog : HostView {
        public required Func<Settlements, CommitMode> Commit { get; init; }
        public Option<Action<CommandDialog>> Configure { get; init; }
        public Option<Preference<bool>> Suppression { get; init; }
        public Option<Redraw> Redraw { get; init; }

        public IO<Unit> Ask(RhinoDoc doc) => Windows.Asked(this, doc);
    }

    public sealed record Popover : HostView {
        public PopoverPosition Position { get; init; } = PopoverPosition.Bottom;
        public PopoverBehavior Behavior { get; init; } = PopoverBehavior.Transient;

        public IO<Unit> At(Control owner, Option<RectangleF> frame) => Windows.Popped(this, owner, frame);
    }

    public sealed record Section : HostView {
        public Seq<CommandItem<IO<Unit>>.Run> Actions { get; init; }
    }

    public sealed record Page : HostView {
        public required PageDialog Kind { get; init; }
        public Func<Settlements, CommitMode> Commit { get; init; } = static _ => new CommitMode.Immediate();
        public bool NavigationBold { get; init; }
        public Option<System.Drawing.Color> NavigationColor { get; init; }
        public Seq<Page> SubPages { get; init; }
    }

    public sealed record PropertiesPage : HostView {
        public required PageSubject Subject { get; init; }
        public Option<int> Index { get; init; }
    }

    public required Type Identity { get; init; }
    public required CommandPresentation Presentation { get; init; }
    public Option<HelpTopic> Help { get; init; }
    public Option<Condition<RowScope>> Enabled { get; init; }
    public Option<Condition<RowScope>> Visible { get; init; }
    public Seq<Func<RowScope, IO<Mounted>>> Children { get; init; }

    public Guid Id => IdOf(Identity);

    public LocalizeStringPair Title => LocalText.Of(Presentation.Caption);

    public string HelpUrl => Conversions.Unset(HelpTopic.Of(Help).Map(static string (topic) => topic));

    public IO<Unit> ShowHelp => HelpTopic.Of(Help).Traverse(static topic => topic.Show).As().Map(static _ => unit);

    public IO<Mounted> Open(Option<RhinoDoc> document) => Open(new RowScope(Identity, document, new CommitMode.Immediate()));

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
            Panel panel => panel.Show(doc, Panels.FloatPanelMode.Show),
            Window window => HostedWindow.Present(window, doc),
            Dialog dialog => dialog.Ask(doc),
            Popover popover => Calls.Of(() => RhinoEtoApp.MainWindowForDocument(doc)).Bind(owner =>
                Windows.Popped(popover, owner, Some(new RectangleF(owner.PointFromScreen(Mouse.Position), SizeF.Empty)), Some(doc))),
            Page page => page.Kind.Open(doc, page.Presentation.Name),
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

public sealed record RowScope(Type Identity, Option<RhinoDoc> Document, CommitMode Mode) {
    public IO<RhinoDoc> DocumentIO => IO.lift(() => Conversions.Required(Document, subject: Identity));

    public Fin<SettingsNode> Settings => SettingsNode.Current.Map(node => node.Child(HostView.IdOf(Identity).ToString("D", CultureInfo.InvariantCulture)));
}

public closed record CommitMode {
    public sealed record Immediate : CommitMode;

    public sealed record Revertible(Settlements Held) : CommitMode;

    public sealed record Deferred(Settlements Held) : CommitMode;

    public sealed record Targets(IO<Seq<RhinoObject>> Objects, IO<Option<RhinoViewport>> Viewport) : CommitMode {
        public IO<Selection> Selected { get; init; } = IO.pure(Selection.Empty);
        public Func<IO<Unit>, IO<Unit>> Modify { get; init; } = static edit => edit;
    }

    public sealed record Contents(IO<Seq<RenderContent>> Selected) : CommitMode;

    public IO<StateSource<T>> Over<T>(StateSource<T> source) where T : notnull
        => this switch {
            Deferred { Held: var held } => held.Opened(StateSource.Deferred(source)),
            Revertible { Held: var held } => held.Opened(StateSource.Revertible(source)),
            Immediate or Targets or Contents => IO.pure(source),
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

    internal static Result Scripted(HostView view, IO<RhinoDoc> document, CommitMode mode)
        => Session.Run((
                from doc in document
                from mounted in view.Open(new RowScope(view.Identity, Some(doc), mode))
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
