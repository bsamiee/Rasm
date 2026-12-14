using System.Drawing;
using System.Runtime.CompilerServices;
using Eto.Forms;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.Input.Custom;
using Rhino.UI;
using Rhino.UI.Controls;
using SuperLinq;

namespace Rasm.RhinoCommon.UI;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ViewBody {

    // --- [STATE]

    private readonly View _row;
    private readonly RowScope _enclosing;
    private readonly EnvIO _scope;
    private readonly Option<Func<ViewBody, IO<Unit>>> _listening;
    private readonly Ref<Option<Owned<Unit>>> _listeners = Ref(Option<Owned<Unit>>.None);
    private readonly Atom<Option<bool>> _showing = Atom(Option<bool>.None);
    private readonly Atom<Option<Standing>> _standing = Atom(Option<Standing>.None);

    private ViewBody(View row, Control content, RowScope nested, RowScope enclosing, BindingGroup group, Seq<IO<Unit>> clicks, Option<Func<ViewBody, IO<Unit>>> listening, EnvIO scope)
        => (_row, Content, Scope, _enclosing, Group, Clicks, _listening, _scope) = (row, content, nested, enclosing, group, clicks, listening, scope);

    public Control Content { get; }
    public RowScope Scope { get; }
    public BindingGroup Group { get; }
    public bool Hidden => _standing.Value.Exists(static held => !held.Shows);
    public int Height => Hidden ? 0 : (int)Math.Ceiling(Content.GetPreferredSize().Height);

    internal Seq<IO<Unit>> Clicks { get; }

    // --- [REALIZATION]

    public static IO<ViewBody> Realize(View row, Seq<Command<Invoke>> actions, RowScope enclosing)
        => ViewOps.Bindings(row, enclosing).Bind(bindings => Nested(row, actions, enclosing, bindings, None));

    public static IO<ViewBody> Disclosed(View row, RowScope enclosing)
        => ViewOps.Bindings(row, enclosing).Bind(bindings => Built(row, [], enclosing, bindings, enclosing.Separated(visible: false), None));

    public static IO<ViewBody> Open(View row, Option<RhinoDoc> document, CommitMode mode, Option<Func<ViewBody, IO<Unit>>> listening)
        => from enclosing in RowScope.Open(document, mode)
           from bindings in ViewOps.Tree(row, enclosing)
           from body in Nested(row, [], enclosing, bindings, listening)
           from opened in body.Scope.Opened(body.Group)
           select body;

    private static IO<ViewBody> Nested(View row, Seq<Command<Invoke>> actions, RowScope enclosing, BindingGroup bindings, Option<Func<ViewBody, IO<Unit>>> listening)
        => from history in IO.lift(
            (from store in row.Store
             from frame in ViewCatalog.Current.Definition.Frames.Choose(static frame => Optional(frame as HistoryFrame)).Head
             select store.Redraw.Match(
                     Some: redraw => enclosing.Document.ToFin(Fault.Of(RhinoReason.Unsupported, row.Identity)).Map(doc => (HistoryScope)new HistoryScope.DocumentScope(doc, redraw)),
                     None: () => new HistoryScope.ApplicationScope(frame.Registry))
                 .Map(reach => new HistoryBinding(row.Identity.GUID, row.Title.Local, bindings, reach, frame.Limits, frame.Clock)))
            .Traverse(static held => held)
            .As())
           let nested = enclosing.Nested(
               SettingsNode.Current.Child(EntryKey.TypeOwner(row.Identity.GUID)),
               history,
               from doc in enclosing.Document
               from locks in row.Store.Bind(static store => store.Locks)
               select locks(doc, row.Identity.GUID))
           from body in Built(row, actions, enclosing, bindings, nested, listening)
           select body;

    private static IO<ViewBody> Built(View row, Seq<Command<Invoke>> actions, RowScope enclosing, BindingGroup bindings, RowScope nested, Option<Func<ViewBody, IO<Unit>>> listening)
        => from scope in IO.env
           from hidden in nested.Shown(visible: false)
           from content in ViewOps.Realize(row.Children, nested)
           from clicks in actions.TraverseM(action => CommandRows.Press(action, nested)).As()
           from built in use(IO.lift(() => new ViewBody(row, content, nested, enclosing, bindings, clicks, listening, scope)), static body => body.Scope.Shown(visible: false))
           from visibility in enclosing.OnVisibility(_ => built.Evaluated)
           select built;

    // --- [CALLBACKS]

    public IO<Unit> Shown(bool visible)
        => from prior in _showing.ValueIO
           from held in writeIO(_showing, visible ? Some(value: true) : prior.Map(static _ => false))
           from toggled in ViewOps.Toggled(_listeners, visible, Listening(when(prior == Some(value: false), Reread).As())).Scoped(_scope).Finally(Evaluated)
           select unit;

    public IO<Unit> Showing => use(Shown(visible: true).Map(_ => this), static body => body.Shown(visible: false)).Map(unit);

    public IO<Unit> Reread => Scope.Changed(Group.Keys());

    // --- [RULES]

    private IO<Unit> Evaluated
        => from shows in Scope.Holds(_row.Visible)
           from enables in Scope.Holds(_row.Enabled)
           from visible in _enclosing.Visibility
           from prior in _standing.ValueIO
           let next = new Standing(_showing.Value.IfNone(noneValue: false), visible, shows, enables)
           from stood in unless(prior == Some(next), Stood(next)).As()
           select unit;

    private IO<Unit> Stood(Standing next)
        => from held in writeIO(_standing, Some(next))
           from set in IO.lift(() => {
               (Content.Visible, Content.Enabled) = (next.Shows, next.Enables);
               SectionHolder.Fitted(Content);
           })
           from availability in Scope.Shown(next.Available)
           from sections in SectionHolder.HolderVisible(Content, next.Available)
           select unit;

    private IO<Unit> Listening(IO<Unit> opened)
        => from heard in Scope.Listen(_ => Evaluated)
           from changed in Subscriptions.Merged((_row.Visible.ToSeq() + _row.Enabled.ToSeq()).Bind(rule => rule.Changes(Scope))).Attach(_ => Evaluated)
           from extra in _listening.Traverse(listen => listen(this)).As()
           from reread in opened
           select unit;

    private sealed record Standing(bool Showing, bool Enclosed, bool Shows, bool Enables) {
        public bool Available => Showing && Enclosed && Shows && Enables;
    }
}

internal sealed class HostedView(Panel frame, Func<IO<(ViewBody Body, Control Frame)>> realize) : IDisposable {

    // --- [STATE]

    private readonly Ref<Option<Owned<ViewBody>>> _realized = Ref(Option<Owned<ViewBody>>.None);
    private int _closed;

    // --- [REALIZATION]

    internal EnvIO Scope { get; } = EnvIO.New(token: CancellationToken.None);

    internal Option<ViewBody> Current => _realized.Value.Map(static held => held.Value);

    internal IO<(ViewBody Body, Control Frame)> Realizing
        => IO.lift(() => {
            ObjectDisposedException.ThrowIf(Volatile.Read(ref _closed) is not 0, this);
            return _realized.Value;
        }).Bind(held => held.Match(
            Some: static owned => IO.pure(owned.Value),
            None: () => Products.Replace(_realized,
                from made in realize()
                from placed in IO.lift(() => { frame.Content = made.Frame; })
                select made.Body).Scoped(Scope)))
            .Map(body => (body, (Control)frame));

    internal static IO<(ViewBody Body, Control Frame)> Opened(View row, Option<RhinoDoc> document, CommitMode mode, Option<Func<ViewBody, IO<Unit>>> listening)
        => from body in ViewBody.Open(row, document, mode, listening)
           from frame in row.Children.Exists(static child => child.Fill)
               ? IO.pure(body.Content)
               : Containers.Frame(() => new RhinoScrollableDialogPanel { Content = body.Content }).Map(static Control (scroll) => scroll)
           select (body, frame);

    internal static IO<(ViewBody Body, Control Frame)> Styled(IO<(ViewBody Body, Control Frame)> opened)
        => opened.Bind(static held => IO.lift(() => {
            held.Frame.UseRhinoStyle();
            return held;
        }));

    // --- [CALLBACKS]

    internal Unit Shown(bool visible)
        => Session.Run(visible
            ? Realizing.Bind(static held => held.Body.Shown(visible: true))
            : Current.Traverse(static body => body.Shown(visible: false)).As().Map(static _ => unit));

    internal bool Activated(bool active) {
        Shown(active);
        return true;
    }

    internal Unit Reread() => Session.Run(Current.Traverse(static body => body.Reread).As());

    internal bool Run(Func<ViewBody, IO<Unit>> step) => Session.Run(Current.Traverse(step).As().Map(static _ => true), failed: false);

    internal static string HelpUrl(View row) => Conversions.Unset(HelpTopic.Of(row.Help).Map(static string (topic) => topic));

    internal static Result Scripted(View row, IO<RhinoDoc> document, CommitMode mode)
        => Session.Run(
            Results.Of(
                from doc in document
                from scope in RowScope.Open(Some(doc), mode)
                from bindings in ViewOps.Tree(row, scope)
                let fields = bindings.Keys().Map(static key => (Caption: EntryKey.Name(key.Path), Key: key))
                let pass =
                    scope.Shown(bindings).Bind(shown => Getters.Choice(doc, new GetterRequest<GetOption, bool>(row.Caption) {
                        Accept = new() { Nothing = Some(new NothingEntry<bool>(None, IO.pure(value: true))) },
                        Options =
                            from field in fields
                            let text = shown.Entries.Find(field.Key)
                            select OptionSpec.Plain(
                                field.Caption,
                                text.Bind(static held => Conversions.Present(held)),
                                hidden: false,
                                _ => Getters.Text(
                                    doc,
                                    new EntryRequest<GetString, string, bool>(field.Caption) { Default = text },
                                    literal: true,
                                    entered => scope.Commit(bindings, new ValueSet(HashMap((field.Key, entered.Value)))).Map(value: false))),
                    }))
                from ended in pass.RepeatUntil(static ended => ended)
                select unit),
            Result.Failure);

    // --- [RELEASE]

    internal IO<Unit> Cleared
        => IO.lift(() => { frame.Content = null; }).OnUiThread().Finally(Products.Clear(_realized)).Scoped(Scope);

    public void Dispose()
        => Session.Run(when(IO.lift(() => Interlocked.Exchange(ref _closed, 1) is 0), Cleared.Finally(IO.lift(Scope.Dispose))).As());
}

internal sealed class HostFrame : Panel {
    internal HostFrame(Func<IO<(ViewBody Body, Control Frame)>> realize) => Hosted = new HostedView(this, realize);

    internal HostedView Hosted { get; }

    protected override void OnPreLoad(EventArgs e) {
        base.OnPreLoad(e);
        Session.Run(Hosted.Realizing);
    }

    protected override void Dispose(bool disposing) {
        Conversions.Present(disposing, Hosted).Iter(static held => held.Dispose());
        base.Dispose(disposing);
    }
}

internal sealed class HostedWindow : Form {
    private readonly HostFrame _frame;

    internal HostedWindow(View.Window row, RhinoDoc document) : base(row.Handler()) {
        Row = row;
        _frame = new HostFrame(() => HostedView.Opened(row, Some(document), new CommitMode.Immediate(), None));
    }

    internal View.Window Row { get; }

    internal HostedView Hosted => _frame.Hosted;

    protected override void OnClosed(EventArgs e) {
        base.OnClosed(e);
        Dispose();
    }

    protected override void Dispose(bool disposing) {
        Conversions.Present(disposing, _frame).Iter(static held => held.Dispose());
        base.Dispose(disposing);
    }
}

public abstract class HostedPanel<TSelf, TView> : Panel, IHelp where TSelf : HostedPanel<TSelf, TView>, IDefined<TView> where TView : View {
    private readonly HostFrame _frame;

    private protected HostedPanel(RhinoDoc document, Func<IO<(ViewBody Body, Control Frame)>, IO<(ViewBody Body, Control Frame)>> finish) {
        _frame = new HostFrame(() => finish(HostedView.Opened(TSelf.Definition, Some(document), new CommitMode.Immediate(), None)));
        Content = _frame;
    }

    private protected HostedView Hosted => _frame.Hosted;

    public string HelpUrl => HostedView.HelpUrl(TSelf.Definition);

    protected override void Dispose(bool disposing) {
        Conversions.Present(disposing, _frame).Iter(static held => held.Dispose());
        base.Dispose(disposing);
    }
}

public abstract class DefinedPanel<TSelf> : HostedPanel<TSelf, View.Panel>, IPanel where TSelf : DefinedPanel<TSelf>, IDefined<View.Panel> {
    protected DefinedPanel(RhinoDoc document) : base(document, identity)
        => TSelf.Definition.MinimumSize.Iter(size => MinimumSize = size);

    public void PanelShown(uint documentSerialNumber, ShowPanelReason reason) => Hosted.Shown(visible: true);

    public void PanelHidden(uint documentSerialNumber, ShowPanelReason reason) => Hosted.Shown(visible: false);

    public void PanelClosing(uint documentSerialNumber, bool onCloseDocument) => Hosted.Shown(visible: false);
}

internal sealed class DefinedOptionsPage : OptionsDialogPage, IDisposable {
    private readonly View.Page _row;
    private readonly Option<RhinoDoc> _document;
    private HostFrame? _frame;

    internal DefinedOptionsPage(View.Page row, Option<RhinoDoc> document) : base(row.Caption) {
        (_row, _document) = (row, document);
        (NavigationTextIsBold, NavigationTextColor) = (row.NavigationBold, Conversions.Unset(row.NavigationColor));
    }

    public override string LocalPageTitle => _row.Title.Local;

    public override Image? PageImage
        => Session.Run(IconSlot.Page.Square.Bind(pixels => _row.Icon.Match(
                Some: icon => Icons.Raster(icon, pixels).Map(static Image? (bitmap) => bitmap),
                None: () => IO.lift(Image? () => Session.PlugIn.Icon(pixels)))),
            failed: null);

    public override HostFrame PageControl
        => _frame ??= new HostFrame(() => HostedView.Styled(HostedView.Opened(_row, _document, _row.Commit, Some(Marking))));

    public override bool ShowApplyButton => _row.Commit.Drafts;

    public override bool ShowDefaultsButton => _row.Store.IsSome;

    public override bool OnActivate(bool active) => active ? PageControl.Hosted.Activated(active) : _frame?.Hosted.Activated(active) ?? true;

    public override void OnHelp() => Session.Run(HelpTopic.Shown(_row.Help));

    public override bool OnApply() => _frame?.Hosted.Run(static body => body.Scope.Apply(body.Group)) ?? true;

    public override void OnCancel() => _frame?.Hosted.Run(static body => body.Scope.Revert(body.Group));

    public override void OnDefaults() => _frame?.Hosted.Run(static body => body.Scope.Commit(body.Group, body.Group.Defaults).Map(unit));

    public override Result RunScript(RhinoDoc doc, RunMode mode) => HostedView.Scripted(_row, IO.pure(doc), new CommitMode.Immediate());

    public void Dispose() => _frame?.Dispose();

    private IO<Unit> Marking(ViewBody body)
        => from listened in body.Scope.Listen(_ => Marked(body))
           from marked in Marked(body)
           select unit;

    private IO<Unit> Marked(ViewBody body)
        => from pending in body.Scope.Pending
           from shows in body.Scope.Holds(_row.Visible)
           from written in IO.lift(() => { Modified = pending; })
           from removed in unless(shows, IO.lift(() => { RemovePage(); })).As()
           select unit;
}

internal sealed class DefinedPropertiesPage(View.PropertiesPage row) : ObjectPropertiesPage, IDisposable {
    private HostFrame? _frame;

    public override string EnglishPageTitle => row.Caption;

    public override string LocalPageTitle => row.Title.Local;

    public override PropertyPageType PageType => row.Subject.Switch(() => base.PageType, objects: static (fallback, held) => held.PageType.IfNone(fallback), viewport: static (_, _) => PropertyPageType.View);

    public override ObjectType SupportedTypes => Objects.Bind(static held => held.SupportedTypes).IfNone(() => base.SupportedTypes);

    public override bool AllObjectsMustBeSupported => Objects.Bind(static held => held.AllObjectsMustBeSupported).IfNone(() => base.AllObjectsMustBeSupported);

    public override bool SupportsSubObjects => Objects.Bind(static held => held.SupportsSubObjects).IfNone(() => base.SupportsSubObjects);

    public override int Index => row.Index.IfNone(() => base.Index);

    public override Icon? PageIcon(Size sizeInPixels)
        => Session.Run(row.Icon.TraverseM(icon => Icons.DrawingIcon(icon, sizeInPixels)).As(), Option<Icon>.None).ValueUnsafe();

    public override HostFrame PageControl
        => _frame ??= new HostFrame(() => HostedView.Styled(HostedView.Opened(row, Optional(new ObjectPropertiesPageEventArgs(this).Document), new CommitMode.Targets(this), Refreshing)));

    private Option<PageSubject.Objects> Objects => row.Subject.Switch(objects: static held => Some(held), viewport: static _ => Option<PageSubject.Objects>.None);

    public override bool ShouldDisplay(ObjectPropertiesPageEventArgs e)
        => Session.Run(
                Fin<bool> () => row.Subject.Switch(
                    (Args: e, Objects: (Func<ObjectPropertiesPageEventArgs, bool>)base.ShouldDisplay),
                    objects: static (state, _) => state.Objects(state.Args),
                    viewport: static (state, held) => Optional(state.Args.Viewport).Exists(port => held.ViewportTypes.Contains(port.ViewportType))),
                failed: false)
            && row.Visible.ForAll(rule => Session.Run(RowScope.Open(Optional(e.Document), new CommitMode.Targets(this)).Bind(rule.Holds), failed: false));

    public override void UpdatePage(ObjectPropertiesPageEventArgs e) => _frame?.Hosted.Reread();

    public override bool OnActivate(bool active) => active ? PageControl.Hosted.Activated(active) : _frame?.Hosted.Activated(active) ?? true;

    public override void OnHelp() => Session.Run(HelpTopic.Shown(row.Help));

    public void Dispose() => _frame?.Dispose();

    public override Result RunScript(ObjectPropertiesPageEventArgs e)
        => HostedView.Scripted(row, IO.lift(() => Conversions.Required(e.Document)), new CommitMode.Targets(this));

    private Option<Func<ViewBody, IO<Unit>>> Refreshing
        => row.Subject.Switch(
            this,
            objects: static (page, _) => Some<Func<ViewBody, IO<Unit>>>(body =>
                from attached in Subscriptions.Merged(body.Scope.Document.ToSeq()
                    .Bind(static document => Seq(
                        Subscriptions.On<RhinoModifyObjectAttributesEventArgs>(static h => RhinoDoc.ModifyObjectAttributes += h, static h => RhinoDoc.ModifyObjectAttributes -= h).Documents(static args => args.DocumentSerialNumber).In(document.RuntimeSerialNumber).Choose(static args => Some(args.RhinoObject.Id)),
                        Subscriptions.Watched<RhinoReplaceObjectEventArgs>(static (watcher, h) => watcher.ReplaceRhinoObject += h).Documents(static args => args.DocumentSerialNumber).In(document.RuntimeSerialNumber).Choose(static args => Some(args.ObjectId)))))
                    .Coalesced(static id => id, static _ => unit)
                    .Attach(changed => when(IO.lift(() => System.Array.Exists(page.SelectedObjects, target => changed.ContainsKey(target.Id))), body.Reread).As())
                select unit),
            viewport: static (_, _) => Option<Func<ViewBody, IO<Unit>>>.None);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ViewOps {

    // --- [STORES]

    public static IO<BindingGroup> Bindings(View view, RowScope scope)
        => view.Store.Bind(static store => store.Bindings).Match(
            Some: stored => scope.DocumentIO.Bind(stored),
            None: () => IO.pure(new BindingGroup(view.Children.Bind(static child => child.Controls).Choose(static rows => rows.Bound).Map(bound => bound(scope)))));

    public static IO<BindingGroup> Tree(View view, RowScope scope)
        => Products.Each(ViewCatalog.Tree(view).Map(held => Bindings(held, scope))).Map(static held => new BindingGroup(held.Bind(static bound => bound.Bindings)));

    // --- [REALIZATION]

    public static IO<Control> Realize(Seq<Child> children, RowScope scope)
        => from stack in Containers.Frame(static () => new RhinoNestedStackLayout(Orientation.Vertical, RhinoLayout.SpacingType.Panel))
           from parts in Runs(children).TraverseM(run => Part(run, scope)).As()
           from configured in IO.lift(() => {
               stack.HorizontalContentAlignment = HorizontalAlignment.Stretch;
               parts.Iter(part => stack.Items.Add(new StackLayoutItem(part.Body, part.Fill)));
           })
           select (Control)stack;

    private static Seq<(Child Lead, Seq<Child> Run)> Runs(Seq<Child> children)
        => toSeq(children.Segment(static (current, previous, _) => !current.IsControl || !previous.IsControl))
            .Map(static run => (Lead: run[0], Run: toSeq(run)));

    private static IO<(Control Body, bool Fill)> Part((Child Lead, Seq<Child> Run) run, RowScope scope)
        => run.Lead.Switch(
                (run.Run, Scope: scope),
                control: static (state, _) => RowTable.Realize(Joined(state.Run.Map(static child => child.AsControl)), state.Scope).Map(static table => table.View),
                holder: static (state, holder) => SectionHolder.Hold(holder, state.Scope).Map(static held => (Control)held),
                container: static (state, container) => Containers.Realize(container, state.Scope))
            .Map(body => (Body: body, Fill: run.Run.Exists(static child => child.Fill)));

    private static ControlRows Joined(Seq<ControlRows> runs)
        => new(scope => runs.TraverseM(rows => rows.Read(scope)).As().Map(static rows => rows.Flatten())) {
            Signals = scope => runs.TraverseM(rows => rows.Signals(scope)).As().Map(static signals => signals.Flatten()),
            Fill = runs.Exists(static rows => rows.Fill),
        };

    // --- [LIFECYCLE]

    public static IO<Unit> Loaded(Control control, IO<Unit> listen)
        => from scope in IO.env
           from held in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           from changes in Subscriptions.Merged(
                   Subscriptions.On<EventArgs>(h => control.LoadComplete += h, h => control.LoadComplete -= h).Choose(static _ => Some(value: true)),
                   Subscriptions.On<EventArgs>(h => control.UnLoad += h, h => control.UnLoad -= h).Choose(static _ => Some(value: false)))
               .Attach(shown => Toggled(held, shown, listen).Scoped(scope))
           from current in IO.lift(() => control.Loaded).Bind(shown => Toggled(held, shown, listen))
           select unit;

    public static IO<Unit> Toggled(Ref<Option<Owned<Unit>>> held, bool shown, IO<Unit> acquire)
        => shown
            ? IO.lift(() => held.Value.IsSome).Bind(present => unless(present, Products.Replace(held, acquire)).As())
            : Products.Clear(held);

    // --- [HANDLERS]

    public static IO<Unit> Handled<TArgs>(Action<EventHandler<TArgs>> add, Action<EventHandler<TArgs>> remove, Action<TArgs> react, [CallerArgumentExpression(nameof(add))] string label = "")
        => Handled<EventHandler<TArgs>, TArgs>(add, remove, static handler => handler, args => fun(react)(args), label);

    public static IO<Unit> Handled<THandler, TArgs>(
        Action<THandler> add, Action<THandler> remove, Func<EventHandler<TArgs>, THandler> adapt, Func<TArgs, Fin<Unit>> react, [CallerArgumentExpression(nameof(add))] string label = "")
        where THandler : Delegate
        => from handler in IO.lift(() => adapt((_, args) => Session.Run(() => react(args), unit, label)))
           from released in Products.Released(() => remove(handler))
           from added in IO.lift(() => add(handler))
           select unit;

    public static HostEvent<TArgs> Admitted<TArgs>(Action<EventHandler<TArgs>> add, Action<EventHandler<TArgs>> remove, Func<TArgs, bool> admits, [CallerArgumentExpression(nameof(add))] string label = "")
        => Subscriptions.On<EventHandler<TArgs>, TArgs>(add, remove, raise => (sender, args) => (admits(args) ? raise : null)?.Invoke(sender, args), label);
}
