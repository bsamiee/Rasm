using System.Drawing;
using System.Globalization;
using System.Runtime.InteropServices;
using Eto.Forms;
using NodaTime.Text;
using NodaTime.TimeZones;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Render.Views;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rhino.Resources;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.UI;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record HolderRow(Seq<View.Section> Above) {
    public Option<View.Section> Fill { get; init; }
    public Seq<View.Section> Below { get; init; }

    internal Seq<View.Section> Sections => Above + Fill.ToSeq() + Below;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class HostedSection : IDisposable {

    // --- [STATE]

    private readonly EtoCollapsibleSection _section;
    private readonly Seq<Command<Invoke>> _actions;
    private readonly Option<Guid> _data;
    private readonly Func<bool> _excluded;
    private readonly HostedView _hosted;
    private readonly Atom<bool> _visible;

    internal HostedSection(EtoCollapsibleSection section, Seq<Command<Invoke>> actions, Option<Guid> data, Func<bool> excluded, bool visible, IO<ViewBody> realize) {
        (_section, _actions, _data, _excluded, _visible) = (section, actions, data, excluded, Atom(visible));
        _hosted = new HostedView(section, () => realize.Map(static body => (Body: body, Frame: body.Content)));
        Session.Run(ViewOps.Loaded(section, Listening).Scoped(_hosted.Scope));
    }

    internal int Height => _hosted.Current.Match(Some: static held => held.Height, None: static () => 0);

    internal bool Hidden => _hosted.Current.Exists(static held => held.Hidden);

    // --- [CALLBACKS]

    internal Option<IHeaderButtonHandler> Header
        => _actions.IsEmpty
            ? None
            : Some<IHeaderButtonHandler>(new HeaderButtons(_section, _actions.Map(static action => action.Appearance), index =>
                Realized.Bind(body => IO.lift(Conversions.Required(body.Clicks.At(index)))).Bind(static click => click)));

    internal Unit Reread() => _hosted.Reread();

    internal void Visible(bool shown) => _hosted.Run(body => body.Shown(_visible.Swap(_ => shown)));

    private IO<ViewBody> Realized
        => IO.lift(() => _hosted.Current).Bind(current => current.Match(
            Some: static body => IO.pure(body),
            None: () => _hosted.Realizing.Bind(made => made.Body.Shown(_visible.Value).Map(_ => made.Body))));

    private IO<Unit> Listening
        => from expander in IO.lift(() => Optional(_section.Parent as Expander))
           let evaluated = IO.lift(() => expander.ForAll(static held => held.Expanded) && !_excluded()).Bind(shows => shows ? Realized.Map(unit) : _hosted.Cleared)
           from expansions in expander.Traverse(held => Subscriptions.On<EventArgs>(h => held.ExpandedChanged += h, h => held.ExpandedChanged -= h).Attach(_ => evaluated)).As()
           from changes in _data.Traverse(type => SectionModels.DataChanged(_section).Attach(changed => when(changed == type, evaluated).As())).As()
           from shows in Subscriptions.On<EventArgs>(h => _section.Shown += h, h => _section.Shown -= h).Attach(_ => evaluated)
           from current in evaluated
           select unit;

    // --- [RELEASE]

    public void Dispose() => _hosted.Dispose();
}

internal sealed class HeaderButtons(Control section, Seq<CommandAppearance> appearances, Func<int, IO<Unit>> click) : IHeaderButtonHandler {
    public bool ButtonDetails(int index, ref Bitmap iconOut, ref string sToolTipOut) {
        (bool Shown, Bitmap Icon, string ToolTip) held = (false, iconOut, sToolTipOut);
        (bool shown, iconOut, sToolTipOut) = Session.Run(
            appearances.At(index).Traverse(appearance => appearance.Icon.Traverse(icon => Icons.Raster(icon, IconSlot.PanelTab, Some(section))).As()
                    .Map(drawn => (Shown: true, Icon: drawn.IfNone(held.Icon), ToolTip: appearance.Text)))
                .As()
                .Map(found => found.IfNone(held)),
            held);
        return shown;
    }

    public bool OnButtonClicked(int index)
        => Session.Run(appearances.At(index).Map(_ => click(index).Map(static _ => true)).IfNone(IO.pure(value: false)), failed: false);

    public Rectangle ButtonRect(int index, Rectangle rectHeader) => Rectangle.Empty;

    public void DeleteThis() { }
}

internal sealed class DefinedSection : EtoCollapsibleSection3, ICollapsibleSection {

    // --- [STATE]

    private readonly View.Section _row;
    private readonly Guid _id;
    private readonly HostedSection _hosted;

    internal DefinedSection(View.Section row, Guid id, bool expanded, Func<EtoCollapsibleSection, IO<ViewBody>> realize) {
        (_row, _id, InitiallyExpanded, SettingsTag) = (row, id, expanded, id.ToString("D", CultureInfo.InvariantCulture));
        _hosted = new HostedSection(this, row.Actions, None, static () => false, visible: false, realize(this));
    }

    // --- [IDENTITY]

    Guid ICollapsibleSection.Id => _id;

    public override string SettingsTag { get; }

    public override bool InitiallyExpanded { get; }

    public override LocalizeStringPair Caption => _row.Title;

    public override Guid PlugInId => Session.PlugIn.Id;

    public override int SectionHeight => _hosted.Height;

    public override bool Hidden => _hosted.Hidden;

    public override IHeaderButtonHandler NewHeaderButtonHandler() => _hosted.Header.IfNone(base.NewHeaderButtonHandler);

    // --- [CALLBACKS]

    internal Option<SectionHolder> Holder { get; private set; }

    public override void OnAttachedToHolder(ICollapsibleSectionHolder2 holder) {
        base.OnAttachedToHolder(holder);
        Holder = Optional(holder as SectionHolder);
    }

    public override void HolderVisible(bool visible) => _hosted.Visible(visible);

    public override void UpdateView(uint flags) => _hosted.Reread();

    // --- [RELEASE]

    protected override void Dispose(bool disposing) {
        Conversions.Present(disposing, _hosted).Iter(static held => held.Dispose());
        base.Dispose(disposing);
    }
}

[Guid("A4920CCB-6B82-4959-8244-D45AF497E98E")]
internal sealed class SectionHolder : EtoCollapsibleSectionHolder2 {

    // --- [STATE]

    private readonly Option<int> _above;

    private SectionHolder(Option<int> above) => _above = above;

    // --- [HOLDS]

    internal static IO<SectionHolder> Hold(HolderRow holder, RowScope scope)
        => from stack in use(() => new SectionHolder(holder.Fill.Map(_ => holder.Above.Count)), Detached)
           from sections in IO.lift(() => holder.Sections.Iter(row => stack.Add(new DefinedSection(row, row.Identity.GUID, expanded: true, _ => ViewBody.Realize(row, row.Actions, scope)))))
           from fitted in IO.lift(stack.Fit)
           select stack;

    internal static IO<SectionHolder> Disclose(ContainerRow.Disclosure disclosure, RowScope scope)
        => from stack in use(static () => new SectionHolder(None), Detached)
           let row = new View.Section { Identity = typeof(SectionHolder), Caption = disclosure.Caption, Children = toSeq(disclosure.Body) }
           let id = UUIDNext.Uuid.NewNameBased(Session.PlugIn.Id, scope.Settings.Match(Some: static node => string.Join('/', node.Path), None: () => disclosure.Caption))
           from added in IO.lift(() => stack.Add(new DefinedSection(row, id, disclosure.Expanded, _ => ViewBody.Disclosed(row, scope))))
           select stack;

    private static void Detached(SectionHolder stack) {
        toSeq(stack.Sections).Strict().Iter(stack.Remove);
        stack.Dispose();
    }

    // --- [CALLBACKS]

    internal static IO<Unit> HolderVisible(Control content, bool visible)
        => IO.lift(() => Nearest(content).Iter(section => section.HolderVisible(visible)));

    private static Seq<EtoCollapsibleSection2> Nearest(Control content)
        => content switch {
            SectionHolder stack => toSeq(stack.Sections.OfType<EtoCollapsibleSection2>()).Strict(),
            Container container and not TabControl => toSeq(container.Controls).Bind(Nearest).Strict(),
            _ => [],
        };

    internal static Unit Fitted(Control content) => Optional(content.Parent as DefinedSection).Bind(static section => section.Holder).Iter(static holder => holder.Fit());

    // --- [LAYOUT]

    private Unit Fit()
        => _above.Iter(count => {
            Seq<ICollapsibleSection> sections = toSeq(Sections).Strict();
            SetFullHeightSection(SectionAt((sections.At(count).Exists(static fill => fill.Hidden) ? sections : sections.Take(count)).Filter(static section => !section.Hidden).Count));
        });

    protected override void OnPreLoad(EventArgs e) {
        base.OnPreLoad(e);
        Session.Run(when(UseScrollbars && Parents.OfType<Scrollable>().Any(), IO.lift(() => { UseScrollbars = false; })).As());
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SectionCommands {

    // --- [ACTIONS]

    public static Command<Invoke>.Run Values { get; } =
        new(new CommandAppearance("section-values", "Values") { Icon = Some(IconResource.Options) },
            new Invoke.Popup(static scope => Historied(scope).Bind(history => Listing(history, scope))));

    public static Command<Invoke>.Run Reset { get; } =
        new(new CommandAppearance("section-reset", "Reset") { Icon = Some(new IconResource(Assets.Rhino.Assembly, ResourceIds.RestoreDefaultsSvg)) },
            new Invoke.Effect(static scope => Historied(scope).Bind(history => scope.Commit(history.Group, history.Group.Defaults)).Map(unit)));

    private static IO<HistoryBinding> Historied(RowScope scope) => IO.lift(() => Conversions.Required(scope.History, subject: typeof(HistoryBinding)));

    // --- [VALUES]

    private static IO<Seq<Seq<Command<Invoke>>>> Listing(HistoryBinding history, RowScope scope)
        => from held in history.History
           let pastes = Clipboard.Instance.ContainsText
           from zone in IO.lift(() => BclDateTimeZone.FromTimeZoneInfo(history.Clock.LocalTimeZone))
           let stamp = LocalDateTimePattern.Create("g", LocalText.Culture)
           let restore = new CommandAppearance("section-restore", "Restore")
           let restores = held.Done.Map(entry => Ran(
               string.Create(CultureInfo.InvariantCulture, $"{restore.Name}-{entry.Serial}"),
               LocalText.Of("{0} at {1}", Described(entry), stamp.Format(entry.At.InZone(zone).LocalDateTime)).Local,
               Heard(history.Restore(entry.Serial), scope)))
           select Seq(
               held.Done.Head.Map(entry => Ran("section-undo", LocalText.Of("Undo {0}", Described(entry)).Local, Heard(history.Undo, scope))).ToSeq()
                   + held.Undone.Head.Map(entry => Ran("section-redo", LocalText.Of("Redo {0}", Described(entry)).Local, Heard(history.Redo, scope))).ToSeq(),
               Ran("section-copy", "Copy values", DataTransfer.Copy(history.Group, None, scope))
                   .Cons(Conversions.Present(pastes, Ran("section-paste", "Paste values", DataTransfer.Paste(history.Group, None, scope))).ToSeq()),
               Conversions.Present(!(held.Done.IsEmpty && held.Undone.IsEmpty), Ran("section-clear", "Clear history", history.Clear)).ToSeq()
                   + Conversions.Present<Command<Invoke>>(!held.Done.IsEmpty, new Command<Invoke>.Menu(restore, [restores])).ToSeq());

    private static Command<Invoke> Ran<T>(string name, string caption, IO<T> run)
        => new Command<Invoke>.Run(new CommandAppearance(name, caption), new Invoke.Effect(_ => run.Map(unit)));

    private static IO<ValueDiff> Heard(IO<ValueDiff> step, RowScope scope)
        => from diff in step
           from changed in scope.Changed(toSeq(diff.Changes.Keys))
           select diff;

    private static string Described(HistoryEntry entry)
        => toSeq(entry.Diff.Changes.Keys) switch {
            [var only] => LocalText.Of(EntryKey.Name(only.Path)).Local,
            var many => LocalText.Of("{0} values", many.Count).Local,
        };
}
