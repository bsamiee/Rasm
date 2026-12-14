using System.Drawing;
using Eto;
using Eto.Forms;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Views;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input;
using Rhino.Render;
using Rhino.UI;
using Rhino.UI.Forms;
using SuperLinq;

namespace Rasm.RhinoCommon.UI;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class HelpTopic {
    public IO<Unit> Show => Products.Accepted(() => RhinoHelp.Show(_value));

    internal static Option<HelpTopic> Of(Option<HelpTopic> row) => row || ViewCatalog.Current.Definition.Help;

    internal static IO<Unit> Shown(Option<HelpTopic> row) => Of(row).Traverse(static topic => topic.Show).As().Map(unit);

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => (value, validationError) = value.TrimOrNullify() is { } trimmed
            ? (trimmed, default(Fault<RhinoReason>))
            : (value, Fault.Of(RhinoReason.Invalid, value));
}

[SmartEnum<OptionsDialogPage.PageType>(SkipIComparable = true, SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class PageDialog {
    public static readonly PageDialog Options = new(OptionsDialogPage.PageType.Options, "OptionsPage", RhinoEtoApp.ApplicationPreferencesWindowForPage);
    public static readonly PageDialog DocumentProperties = new(OptionsDialogPage.PageType.DocumentProperties, "DocumentPropertiesPage", RhinoEtoApp.DocumentPropertiesWindowForPage);

    private string Command { get; }

    [UseDelegateFromConstructor]
    public partial Window? WindowForPage(OptionsDialogPage page);

    public IO<Unit> Open(RhinoDoc doc, string englishTitle)
        => IO.lift(() => Conversions.Required(RhinoGet.StringToCommandOptionName(englishTitle)))
            .Bind(name => new Macro(Command, [new ScriptStep.Literal(new ScriptValue.Named(name))]).Run(doc));
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record PageSubject {
    public sealed record Objects : PageSubject {
        public Option<ObjectType> SupportedTypes { get; init; }
        public Option<bool> AllObjectsMustBeSupported { get; init; }
        public Option<bool> SupportsSubObjects { get; init; }
        public Option<PropertyPageType> PageType { get; init; }
    }

    public sealed record Viewport(HashSet<ViewportType> ViewportTypes) : PageSubject;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Placement {
    public sealed record Last : Placement;

    public sealed record Into(Guid DockBar) : Placement;

    public sealed record Beside(Guid Panel) : Placement;

    public sealed record Floating : Placement;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record View {
    public required Type Identity { get; init => field = Conversions.Identified(value).ThrowIfFail(); }
    public required string Caption { get; init; }
    public Option<IconResource> Icon { get; init; }
    public Option<HelpTopic> Help { get; init; }
    public Option<RowRule> Enabled { get; init; }
    public Option<RowRule> Visible { get; init; }
    public Option<ViewStore> Store { get; init; }
    public Seq<Child> Children { get; init; }

    internal LocalizeStringPair Title => LocalText.Of(Caption);

    public sealed record Window : View {
        public Func<Form.IHandler> Handler { get; init; } = static () => Platform.Instance.Create<Form.IHandler>();
        public Option<Action<Form>> Configure { get; init; }
    }

    public sealed record Dialog : View {
        public required bool Cancelable { get; init; }
        public Option<Action<CommandDialog>> Configure { get; init; }
        public Option<Preference<bool>> Suppression { get; init; }
    }

    public sealed record Panel : View {
        public Option<PanelType> Kind { get; init; }
        public Placement Placement { get; init; } = new Placement.Last();
        public Option<Eto.Drawing.Size> MinimumSize { get; init; }
    }

    public sealed record Section : View {
        public Seq<Command<Invoke>> Actions { get; init; }
    }

    public sealed record Page : View {
        public required PageDialog Kind { get; init; }
        public required CommitMode Commit { get; init; }
        public bool NavigationBold { get; init; }
        public Option<Color> NavigationColor { get; init; }
        public Seq<Page> SubPages { get; init; }

        public static Page Preferences(Type key, string caption, PageDialog dialog, params Seq<Row> rows)
            => new() { Identity = key, Caption = caption, Kind = dialog, Commit = new CommitMode.Immediate(), Children = [ControlRows.Fixed(rows)] };
    }

    public sealed record PropertiesPage : View {
        public required PageSubject Subject { get; init; }
        public Option<int> Index { get; init; }

        public static PropertiesPage Of<TObject>(Type key, string caption, ObjectType supported, Func<Seq<TObject>, Seq<Row>> rows) where TObject : RhinoObject
            => new() {
                Identity = key,
                Caption = caption,
                Subject = new PageSubject.Objects { SupportedTypes = supported },
                Children = [new ControlRows(scope => scope.Mode.Map(mode => rows(mode.SwitchPartially(
                    @default: static _ => Seq<TObject>(),
                    targets: static targets => toSeq(targets.Page.GetSelectedObjects<TObject>())))))],
            };
    }

    public sealed record Tab : View {
        public required EngineScope Scope { get; init; }
    }

    public sealed record Pane : View {
        public required EngineScope Scope { get; init; }
        public required bool InitialShow { get; init; }
        public RenderPanels.ExtraSidePanePosition Position { get; init; } = RenderPanels.ExtraSidePanePosition.Left;
    }

    public sealed record ContentSection : View {
        public required ContentScope Scope { get; init; }
        public Seq<Command<Invoke>> Actions { get; init; }
    }
}

public sealed record ViewStore {
    public Option<RedrawPolicy> Redraw { get; init; }
    public Option<Func<RhinoDoc, Guid, Preference<HashSet<EntryKey>>>> Locks { get; init; }
    public Option<Func<RhinoDoc, IO<BindingGroup>>> Bindings { get; init; }
}

[AdHocUnion<ControlRows, HolderRow, ContainerRow>(T1Name = "Control", T2Name = "Holder", T3Name = "Container")]
public sealed partial class Child {
    internal bool Fill
        => Switch(control: static row => row.Fill, holder: static _ => true, container: static row => row.Map(split: true, tabs: true, disclosure: false, tiles: false));

    internal Option<string> Name
        => IsContainer
            ? AsContainer.SwitchPartially(@default: static _ => Option<string>.None, split: static split => Some(split.Name), disclosure: static disclosure => Some(disclosure.Caption))
            : None;

    internal Seq<ControlRows> Controls
        => Descendants.Choose(static child => child.IsControl ? Some(child.AsControl) : None);

    internal Seq<View.Section> Sections
        => Descendants.Bind(static child => child.IsHolder ? child.AsHolder.Sections : []);

    private Seq<Child> Nested
        => IsContainer
            ? AsContainer.Switch(
                split: static split => toSeq(split.First) + toSeq(split.Second),
                tabs: static tabs => toSeq(tabs.Pages).Bind(static page => toSeq(page.Body)),
                disclosure: static disclosure => toSeq(disclosure.Body),
                tiles: static _ => Seq<Child>())
            : [];

    private Seq<Child> Descendants => toSeq(SuperEnumerable.TraverseDepthFirst(this, static child => child.Nested));
}

public sealed record ViewCatalog(PlugInDefinition Definition, Seq<View> Rows) {
    private static readonly Atom<Option<ViewCatalog>> s_loaded = Atom(Option<ViewCatalog>.None);

    internal static ViewCatalog Current
        => s_loaded.Value.IfNone(static () => throw new InvalidOperationException($"{typeof(ViewCatalog).Assembly.GetName().Name} holds no loaded view catalog"));

    internal static IO<Unit> Load(ViewCatalog catalog)
        => from published in IO.lift(() => s_loaded.Swap(_ => Some(catalog)))
           from registered in unless(RhinoApp.IsRunningHeadless, Products.Each(Seq(
               ViewRegistration.RegisterPanels(),
               when(catalog.Rows.Exists(static view => view is View.ContentSection),
                   Subscriptions.On<AddCustomUISectionsEventArgs>(static h => AddCustomUISections.OnAddCustomUISections += h, static h => AddCustomUISections.OnAddCustomUISections -= h)
                       .Attach(static args => IO.lift(() => Current.Listed<View.ContentSection>().Iter(row => args.ExpandableContentUI.AddSection(new DefinedContentSection(row)))))).As(),
               when(catalog.Rows.Exists(static view => view is View.Panel),
                   Subscriptions.On<NotificationEventArgs>(static h => Application.Instance.NotificationActivated += h, static h => Application.Instance.NotificationActivated -= h)
                       .Attach(static args => IO.lift(() =>
                               parseGuid(args.UserData).Bind(static id => Current.Listed<View.Panel>().Find(held => held.Identity.GUID == id)))
                           .Bind(static found => found.Traverse(static panel => Showing.Show(panel)).As()).Map(unit))).As(),
               Toolbars.Registered(catalog.Definition.Toolbars))).Map(unit)).As()
           select unit;

    internal Seq<TCase> Listed<TCase>() where TCase : View
        => Rows.Choose(static view => Optional(view as TCase));

    internal static Seq<View> Tree(View view)
        => toSeq(SuperEnumerable.TraverseDepthFirst(view, static held => held.Children.Bind(static child => child.Sections)));
}
