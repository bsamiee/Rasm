using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.UI;
using Rhino.UI.Controls;

namespace Rasm.RhinoCommon.UI.Views;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class HostedView(Eto.Forms.Panel frame, Func<IO<Mounted>> mount) : IDisposable {

    // --- [STATE]

    private readonly Ref<Option<Owned<Mounted>>> _mounted = Ref(Option<Owned<Mounted>>.None);
    private readonly Ref<Option<Owned<Unit>>> _listening = Ref(Option<Owned<Unit>>.None);
    private readonly Atom<Option<bool>> _shown = Atom(Option<bool>.None);
    private int _closed;

    internal EnvIO Scope { get; } = EnvIO.New(token: CancellationToken.None);

    internal Option<Mounted> Current => _mounted.Value.Map(static held => held.Value);

    // --- [MOUNTING]

    internal IO<Mounted> Mounting
        => from open in IO.lift(() => Fault.Unless(Volatile.Read(ref _closed) is 0, RhinoReason.Unavailable, frame))
           from held in _mounted.ValueIO
           from mounted in held.Match(
               Some: static owned => IO.pure(owned.Value),
               None: () => Products.Replace(_mounted,
                   from made in mount()
                   from placed in IO.lift(() => frame.Content = made.Content).OnMainThread
                   select made).Scoped(Scope))
           select mounted;

    internal static IO<Mounted> Opened(HostView view, RowScope scope)
        => from identified in IO.lift(Conversions.Identified(view.Identity))
           from stacked in Stacked(view.Children, scope)
           let ruled = from shows in RowRule.Applies(view.Visible, scope)
                       from enables in RowRule.Applies(view.Enabled, scope)
                       from set in IO.lift(() => (stacked.Content.Visible, stacked.Content.Enabled) = (shows, enables)).OnMainThread
                       select unit
           from first in ruled
           select stacked with {
               Listen = stacked.Listen
                   >> Monoid.combine((view.Visible.ToSeq() + view.Enabled.ToSeq()).Map(rule => rule.Changed(scope))).Within(_ => ruled),
               Reread = stacked.Reread >> ruled,
           };

    internal static IO<Mounted> Stacked(Seq<Child> children, RowScope scope)
        => from parts in children.MapM(child => child.Mount(scope))
           from stack in use(static () => new RhinoNestedStackLayout(Eto.Forms.Orientation.Vertical, RhinoLayout.SpacingType.Panel) {
               HorizontalContentAlignment = Eto.Forms.HorizontalAlignment.Stretch,
           })
           from placed in IO.lift(() => parts.Iter(part => stack.Items.Add(new Eto.Forms.StackLayoutItem(part.Content, part.Fills))))
           let joined = Mounted.Joined(stack, parts)
           from framed in joined.Fills
               ? IO.pure<Eto.Forms.Control>(stack)
               : use(() => new RhinoScrollableDialogPanel { Content = stack }).Map(static Eto.Forms.Control (scroll) => scroll)
           select joined with { Content = framed };

    internal static IO<Mounted> Styled(IO<Mounted> opened) => opened.Bind(static mounted => IO.lift(mounted.Content.UseRhinoStyle).Map(_ => mounted));

    // --- [SHOWING]

    internal IO<Unit> Showing(bool visible)
        => from prior in _shown.ValueIO
           from held in _shown.SwapIO(current => visible ? Some(value: true) : current.Map(static _ => false))
           from mounted in visible ? Mounting.Map(static made => Some(made)) : IO.pure(Current)
           from listened in mounted.Traverse(made => Toggled(_listening, visible, made.Listen >> when(prior == Some(value: false), made.Reread).As())).As().Scoped(Scope)
           select unit;

    internal Unit Reread() => ignore(Session.Run(Current.Traverse(static mounted => mounted.Reread).As()));

    internal bool Run(Func<Mounted, IO<Unit>> step) => Session.Run(Current.Traverse(step).As().Map(static _ => true)).IfFail(alternative: false);

    internal static IO<Unit> Toggled(Ref<Option<Owned<Unit>>> held, bool shown, IO<Unit> acquire)
        => iff(shown, IO.lift(() => held.Value.IsSome).Bind(present => unless(present, Products.Replace(held, acquire)).As()), Products.Clear(held)).As();

    internal static IO<Unit> Loaded(Eto.Forms.Control control, IO<Unit> listen)
        => from scope in IO.env
           from held in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           from changes in (HostEvent.Of<EventArgs>(h => control.LoadComplete += h, h => control.LoadComplete -= h).Choose(static _ => Some(value: true))
                   + HostEvent.Of<EventArgs>(h => control.UnLoad += h, h => control.UnLoad -= h).Choose(static _ => Some(value: false)))
               .Within(shown => Toggled(held, shown, listen).Scoped(scope))
           from current in IO.lift(() => control.Loaded).Bind(shown => Toggled(held, shown, listen))
           select unit;

    internal static string HelpUrl(HostView view) => Conversions.Unset(HelpTopic.Of(view.Help).Map(static string (topic) => topic));

    internal static Result Scripted(HostView view, IO<RhinoDoc> document, CommitMode mode)
        => Session.Run((
                from doc in document
                from mounted in Opened(view, new RowScope(view.Identity, Some(doc), mode))
                from asked in mounted.Scripted(doc)
                select unit).Bracket())
            .ToResult()
            .IfFail(Result.Failure);

    // --- [RELEASE]

    internal IO<Unit> Cleared
        => (from released in Products.Clear(_listening)
            from emptied in IO.lift(() => frame.Content = null).OnMainThread
            from dropped in Products.Clear(_mounted)
            select unit).Scoped(Scope);

    public void Dispose() => ignore(Session.Run(when(IO.lift(() => Interlocked.Exchange(ref _closed, 1) is 0), Cleared.Ensuring(IO.lift(Scope.Dispose))).As()));
}

public class HostFrame : Eto.Forms.Panel {
    internal HostFrame(Func<IO<Mounted>> mount) => Hosted = new HostedView(this, mount);

    internal HostedView Hosted { get; }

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
    private readonly Lazy<HostFrame> _frame = new(() => new HostFrame(() => HostedView.Styled(mount())));

    internal HostFrame Control => _frame.Value;

    private Option<HostFrame> Opened => _frame.IsValueCreated ? Some(_frame.Value) : None;

    internal bool Activated(bool active)
        => Session.Run((active ? Some(_frame.Value) : Opened).Traverse(frame => frame.Hosted.Showing(active)).As().Map(static _ => true)).IfFail(alternative: false);

    internal Unit Reread() => Opened.Iter(static frame => frame.Hosted.Reread());

    internal bool Run(Func<Mounted, IO<Unit>> step) => Opened.ForAll(frame => frame.Hosted.Run(step));

    public void Dispose() => Opened.Iter(static frame => frame.Dispose());
}

public abstract class HostedPanel<TSelf, TView> : HostFrame, IHelp where TSelf : HostedPanel<TSelf, TView>, IDefined<TView> where TView : HostView {
    private protected HostedPanel(RhinoDoc document, Func<IO<Mounted>, IO<Mounted>> finish)
        : base(() => finish(HostedView.Opened(TSelf.Definition, new RowScope(TSelf.Definition.Identity, Some(document), new CommitMode.Immediate())))) { }

    public string HelpUrl => HostedView.HelpUrl(TSelf.Definition);
}
