using System.Globalization;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Views;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Runtime;
using Rhino.UI;
using Rhino.UI.Forms;

namespace Rasm.RhinoCommon.UI.Views;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class HelpTopic {
    public IO<Unit> Show => Calls.Accepted(() => RhinoHelp.Show(_value)).OnMainThread;

    internal static Option<HelpTopic> Of(Option<HelpTopic> declared) => declared || ViewCatalog.Current.ToOption().Bind(static catalog => catalog.Help);

    internal static IO<Unit> Shown(Option<HelpTopic> declared) => Of(declared).Traverse(static topic => topic.Show).As().Map(static _ => unit);

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => (value, validationError) = value.TrimOrNullify() switch {
            { } trimmed => (trimmed, default(Fault<RhinoReason>)),
            null => (value, Fault.Of(RhinoReason.Invalid, value)),
        };
}

public closed record HostView {
    public required Type Identity { get; init; }
    public required Presentation Presentation { get; init; }
    public Option<HelpTopic> Help { get; init; }
    public Option<Condition<RowScope>> Enabled { get; init; }
    public Option<Condition<RowScope>> Visible { get; init; }
    public Seq<Child> Children { get; init; }

    internal LocalizeStringPair Title => LocalText.Of(Presentation.Caption);

    public IO<Unit> Show(RhinoDoc doc)
        => (this switch {
            Panel panel => panel.Show(doc, Panels.FloatPanelMode.Show),
            Window window => HostedWindow.Present(window, doc),
            Dialog dialog => dialog.Ask(doc),
            Popover popover => Calls.Of(() => RhinoEtoApp.MainWindowForDocument(doc)).Bind(owner =>
                Windows.Popped(popover, owner, Some(new Eto.Drawing.RectangleF(owner.PointFromScreen(Eto.Forms.Mouse.Position), Eto.Drawing.SizeF.Empty)), Some(doc))),
            Page page => page.Kind.Open(doc, page.Presentation.Name),
            PropertiesPage => new HostPanel(PanelIds.ObjectProperties).Show(doc),
            Section or Tab or Pane or ContentSection => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, Identity)),
        }).OnMainThread;

    public sealed record Panel : HostView {
        public Option<PanelType> Kind { get; init; }
        public DockPlacement Placement { get; init; } = new DockPlacement.Last();
        public Option<Eto.Drawing.Size> MinimumSize { get; init; }
        public Func<RhinoDoc, PanelClose, IO<Unit>> Closing { get; init; } = static (_, _) => unitIO;

        public PanelType PanelKind => Kind.IfNone(PanelType.PerDoc);

        public HostPanel Host => new(Identity.GUID) { Kind = PanelKind };

        public CommandDefinition Command
            => new(Presentation.Name, new CommandInput.Document(run => run.Mode switch {
                RunMode.Scripted => Floated(run.Document, Some(Panels.FloatPanelMode.Toggle)),
                RunMode.Interactive => Show(run.Document, Panels.FloatPanelMode.Toggle),
            })) {
                Help = Help,
            };

        internal IO<Unit> Floated(RhinoDoc doc, Option<Panels.FloatPanelMode> unanswered)
            => (Prompt.Of(
                    Presentation.Caption,
                    new ValueRequest<Panels.FloatPanelMode>(new Domain<Panels.FloatPanelMode>.Offered(toSeq(Enum.GetValues<Panels.FloatPanelMode>()))),
                    static entered => IO.pure(Some(entered.Value))) with {
                Accepts = new() { Nothing = new NothingEntry<Option<Panels.FloatPanelMode>>(None, IO.pure(unanswered)) },
            })
                .Ask(doc)
                .Bind(mode => mode.Traverse(chosen => Show(doc, chosen)).As().Map(static _ => unit));

        public IO<Unit> Show(Panels.FloatPanelMode mode)
            => (PanelKind == PanelType.System && !HostUtils.RunningOnOSX
                ? ShowApplication(mode)
                : IO.lift(static () => Conversions.Required(RhinoDoc.ActiveDoc)).Bind(doc => Show(doc, mode))).OnMainThread;

        public IO<Unit> Show(RhinoDoc doc, Panels.FloatPanelMode mode)
            => (PanelKind == PanelType.System && !HostUtils.RunningOnOSX
                ? ShowApplication(mode)
                : (Placement, mode) switch {
                    (DockPlacement.Floating, _) => Host.Float(doc, mode),
                    (_, Panels.FloatPanelMode.Show) => Host.Place(doc, Placement),
                    (_, Panels.FloatPanelMode.Hide) => Host.Close(doc),
                    (_, Panels.FloatPanelMode.Toggle) => Host.Visible(doc, isSelectedTab: true).Bind(shown => Show(doc, shown ? Panels.FloatPanelMode.Hide : Panels.FloatPanelMode.Show)),
                }).OnMainThread;

        private IO<Unit> ShowApplication(Panels.FloatPanelMode mode)
            => (Placement, mode) switch {
                (DockPlacement.Floating, _) => Host.Float(mode),
                (_, Panels.FloatPanelMode.Show) => Host.Place(Placement),
                (_, Panels.FloatPanelMode.Hide) => Host.Close(),
                (_, Panels.FloatPanelMode.Toggle) => Host.Visible(isSelectedTab: true).Bind(shown => ShowApplication(shown ? Panels.FloatPanelMode.Hide : Panels.FloatPanelMode.Show)),
            };
    }

    public sealed record Window : HostView {
        public Func<Eto.Forms.Form.IHandler> Handler { get; init; } = static () => Eto.Platform.Instance.Create<Eto.Forms.Form.IHandler>();
        public Option<Action<Eto.Forms.Form>> Configure { get; init; }
    }

    public sealed record Dialog : HostView {
        public required Func<Settlements, CommitMode> Commit { get; init; }
        public Option<Action<CommandDialog>> Configure { get; init; }
        public Option<Preference<bool>> Suppression { get; init; }
        public Option<Redraw> Redraw { get; init; }

        public IO<Unit> Ask(RhinoDoc doc) => Windows.Asked(this, doc);
    }

    public sealed record Popover : HostView {
        public Eto.Forms.PopoverPosition Position { get; init; } = Eto.Forms.PopoverPosition.Bottom;
        public Eto.Forms.PopoverBehavior Behavior { get; init; } = Eto.Forms.PopoverBehavior.Transient;

        public IO<Unit> At(Eto.Forms.Control owner, Option<Eto.Drawing.RectangleF> frame) => Windows.Popped(this, owner, frame);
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

    public sealed record Tab : HostView {
        public required EngineScope Scope { get; init; }
    }

    public sealed record Pane : HostView {
        public required EngineScope Scope { get; init; }
        public required bool InitialShow { get; init; }
        public RenderPanels.ExtraSidePanePosition Position { get; init; } = RenderPanels.ExtraSidePanePosition.Left;
    }

    public sealed record ContentSection : HostView {
        public required ContentScope Scope { get; init; }
        public Seq<CommandItem<IO<Unit>>.Run> Actions { get; init; }
    }
}

public abstract record Child {
    public abstract IO<Mounted> Mount(RowScope scope);

    public static Child Hosted(Func<RowScope, IO<Eto.Forms.Control>> open) => new HostedChild(open);

    private sealed record HostedChild(Func<RowScope, IO<Eto.Forms.Control>> Open) : Child {
        public override IO<Mounted> Mount(RowScope scope) => Open(scope).Map(static control => new Mounted(control) { Fills = true });
    }
}

public sealed record Mounted(Eto.Forms.Control Content) {
    public bool Fills { get; init; }
    public IO<Unit> Listen { get; init; } = unitIO;
    public IO<Unit> Reread { get; init; } = unitIO;
    public IO<Unit> Reset { get; init; } = unitIO;
    public HostEvent<Unit> Edited { get; init; } = HostEvent.Empty<Unit>();
    public Func<RhinoDoc, IO<Unit>> Scripted { get; init; } = static _ => unitIO;

    internal static Mounted Joined(Eto.Forms.Control stack, Seq<Mounted> parts)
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

    public Fin<SettingsNode> Settings => SettingsNode.Current.Map(node => node.Child(Identity.GUID.ToString("D", CultureInfo.InvariantCulture)));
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
