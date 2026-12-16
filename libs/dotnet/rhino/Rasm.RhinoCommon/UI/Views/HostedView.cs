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
    private bool _shown;
    private bool _disposed;

    internal EnvIO Scope { get; } = EnvIO.New(token: CancellationToken.None);

    internal Option<Mounted> Current => _mounted.Value.Map(static held => held.Value);

    // --- [MOUNTING]

    internal IO<Mounted> Mounting
        => (from open in IO.lift(() => Fault.Unless(!_disposed, RhinoReason.Unavailable, frame))
            from mounted in Current.Match(
                Some: static made => IO.pure(made),
                None: () => Scopes.Replace(_mounted, mount()).Bind(made =>
                    IO.lift(() => frame.Content = made.Content).Map(_ => made)
                    | @catch(error => Cleared >> IO.fail<Mounted>(error))))
            select mounted).OnMainThread.Scoped(Scope);

    internal static IO<Mounted> Opened(HostView view, RowScope scope)
        => from identified in IO.lift(Conversions.Identified(view.Identity))
           from stacked in Stacked(view.Children, scope)
           let rules = view.Visible.ToSeq() + view.Enabled.ToSeq()
           let evaluated = Evaluate(view, scope, stacked.Content)
           from applied in rules.IsEmpty ? unitIO : evaluated
           select rules.IsEmpty ? stacked : stacked with {
               Listen = stacked.Listen >> Monoid.combine(rules.Map(rule => rule.Changed(scope))).Within(_ => evaluated),
               Reread = stacked.Reread >> evaluated,
           };

    private static IO<Unit> Evaluate(HostView view, RowScope scope, Eto.Forms.Control content)
        => from shows in RowRule.Applies(view.Visible, scope)
           from enables in RowRule.Applies(view.Enabled, scope)
           from applied in IO.lift(() => {
               (content.Visible, content.Enabled) = (shows, enables);
           }).OnMainThread
           select unit;

    internal static IO<Mounted> Stacked(Seq<Child> children, RowScope scope)
        => from parts in children.MapM(child => child.Mount(scope)).Map(static parts => parts.Strict())
           from stack in use(() => new RhinoNestedStackLayout(Eto.Forms.Orientation.Vertical, RhinoLayout.SpacingType.Panel) {
               HorizontalContentAlignment = Eto.Forms.HorizontalAlignment.Stretch,
           })
           from placed in IO.lift(() => parts.Iter(part => stack.Items.Add(new Eto.Forms.StackLayoutItem(part.Content, part.Fills))))
           let joined = Mounted.Joined(stack, parts)
           from content in joined.Fills
               ? IO.pure<Eto.Forms.Control>(stack)
               : use(() => new RhinoScrollableDialogPanel { Content = stack }).Map(static Eto.Forms.Control (scroll) => scroll)
           select joined with { Content = content };

    internal static IO<Mounted> Styled(IO<Mounted> opened)
        => opened.Bind(static mounted => IO.lift(mounted.Content.UseRhinoStyle).Map(_ => mounted).OnMainThread);

    // --- [VISIBILITY]

    internal IO<Unit> Showing(bool visible)
        => IO.lift(() => !_disposed && visible).Bind(show =>
            show
                ? Mounting.Bind(made => Toggled(_listening, true,
                    made.Listen >> when(_shown, made.Reread).As() >> IO.lift(() => { _shown = true; })))
                : Scopes.Clear(_listening)).OnMainThread.Scoped(Scope);

    internal Unit Reread() => ignore(Session.Run(Current.Traverse(static made => made.Reread).As()));

    internal bool Run(Func<Mounted, IO<Unit>> step) => Session.Run(Current.Traverse(step).As()).IsSucc;

    private static IO<Unit> Toggled(Ref<Option<Owned<Unit>>> held, bool shown, IO<Unit> acquire)
        => shown
            ? IO.lift(() => held.Value.IsNone).Bind(empty => when(empty, Scopes.Replace(held, acquire)).As())
            : Scopes.Clear(held);

    internal static IO<Unit> Loaded(Eto.Forms.Control control, IO<Unit> listen)
        => from scope in IO.env
           from held in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
           let edges = HostEvent.Of<EventArgs>(h => control.LoadComplete += h, h => control.LoadComplete -= h).Choose(static _ => Some(value: true))
               + HostEvent.Of<EventArgs>(h => control.UnLoad += h, h => control.UnLoad -= h).Choose(static _ => Some(value: false))
           from subscribed in edges.Within(shown => Toggled(held, shown, listen).OnMainThread.Scoped(scope))
           from loaded in IO.lift(() => control.Loaded)
           from current in Toggled(held, loaded, listen)
           select unit;

    internal static string HelpUrl(HostView view) => Conversions.Unset(HelpTopic.Of(view.Help).Map(static string (topic) => topic));

    internal static Result Scripted(HostView view, IO<RhinoDoc> document, CommitMode mode)
        => Session.Run((
                from doc in document
                from mounted in Opened(view, new RowScope(view.Identity, Some(doc), mode))
                from asked in mounted.Scripted(doc)
                select unit).OnMainThread.Bracket())
            .ToResult()
            .IfFail(Result.Failure);

    // --- [RELEASE]

    internal IO<Unit> Cleared
        => Scopes.Clear(_listening)
            .Ensuring(IO.lift(() => {
                frame.Content = null;
                _shown = false;
            }).Ensuring(Scopes.Clear(_mounted)))
            .OnMainThread.Scoped(Scope);

    public void Dispose()
        => ignore(Session.Run(IO.lift(() => !_disposed).Bind(open => when(open,
            IO.lift(() => { _disposed = true; }) >> Cleared.Ensuring(IO.lift(Scope.Dispose))).As()).OnMainThread));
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

    private Option<HostFrame> Opened => _frame.IsValueCreated ? Some(Control) : None;

    internal bool Activated(bool active)
        => Session.Run((active ? Some(Control) : Opened).Traverse(frame => frame.Hosted.Showing(active)).As()).IsSucc;

    internal Unit Reread() => Opened.Iter(static frame => frame.Hosted.Reread());

    internal bool Run(Func<Mounted, IO<Unit>> step) => Opened.ForAll(frame => frame.Hosted.Run(step));

    public void Dispose() => Opened.Iter(static frame => frame.Dispose());
}

public abstract class HostedPanel<TSelf, TView> : HostFrame, IHelp where TSelf : HostedPanel<TSelf, TView>, IDefined<TView> where TView : HostView {
    private protected HostedPanel(RhinoDoc document, Func<IO<Mounted>, IO<Mounted>> finish)
        : base(() => finish(HostedView.Opened(TSelf.Definition, new RowScope(TSelf.Definition.Identity, Some(document), new CommitMode.Immediate())))) { }

    public string HelpUrl => HostedView.HelpUrl(TSelf.Definition);
}
