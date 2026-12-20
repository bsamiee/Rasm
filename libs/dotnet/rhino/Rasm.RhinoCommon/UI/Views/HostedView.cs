using Eto.Forms;
using Rasm.RhinoCommon.Commands;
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

internal sealed class HostedView(Panel frame, Func<IO<Mounted>> mount) : IDisposable {

    // --- [STATE]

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

    private static IO<Unit> Evaluate(HostView view, RowScope scope, Control content)
        => from shows in Condition.Applies(view.Visible, scope)
           from enables in Condition.Applies(view.Enabled, scope)
           from applied in IO.lift(() => {
               (content.Visible, content.Enabled) = (shows, enables);
           }).OnMainThread
           select unit;

    internal static IO<Mounted> Stacked(Seq<Func<RowScope, IO<Mounted>>> children, RowScope scope)
        => children.MapM(child => child(scope)).Bind(static parts => parts switch {
            [{ Fills: true } single] => IO.pure(single),
            _ => from stack in use(static () => new RhinoNestedStackLayout(RhinoLayout.SpacingType.Panel) { HorizontalContentAlignment = HorizontalAlignment.Stretch })
                 from placed in IO.lift(() => parts.Iter(part => stack.Items.Add(new StackLayoutItem(part.Content, part.Fills))))
                 let joined = Mounted.Joined(stack, parts)
                 from mounted in joined.Fills ? IO.pure(joined) : use(() => new RhinoScrollableDialogPanel { Content = stack }).Map(scroll => joined with { Content = scroll })
                 select mounted,
        });

    internal static IO<Mounted> Styled(IO<Mounted> opened) => opened.Bind(static mounted => IO.lift(mounted.Content.UseRhinoStyle).Map(_ => mounted).OnMainThread);

    // --- [VISIBILITY]

    internal IO<Unit> Showing(bool visible)
        => IO.lift(() => {
            bool resume = Current.IsSome;
            return _disposed ? unitIO : Toggled(_listening, visible, Mounting.Bind(made => made.Listen >> when(resume, made.Reread).As()));
        }).Flatten().OnMainThread.Scoped(Scope);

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
            .Ensuring(IO.lift(() => { frame.Content = null; }).Ensuring(Scopes.Clear(_mounted)))
            .OnMainThread.Scoped(Scope);

    public void Dispose()
        => ignore(IO.lift(() => _disposed).Bind(disposed => unless(disposed,
            IO.lift(() => { _disposed = true; }) >> Cleared.Ensuring(IO.lift(Scope.Dispose))).As()).OnMainThread.RunSafe().IfFail(static error => Session.Failed(error)));
}

public class HostFrame : Panel {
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

    internal bool Activated(bool active) => Session.Run((active ? Some(Control) : Opened).Traverse(frame => frame.Hosted.Showing(active)).As()).IsSucc;

    internal Unit Reread() => Opened.Iter(static frame => frame.Hosted.Reread());

    internal bool Run(Func<Mounted, IO<Unit>> step) => Opened.ForAll(frame => frame.Hosted.Run(step));

    public void Dispose() => Opened.Iter(static frame => frame.Dispose());
}

public abstract class HostedPanel<TSelf, TView> : HostFrame, IHelp where TSelf : HostedPanel<TSelf, TView>, IDefined<TView> where TView : HostView {
    private protected HostedPanel(RhinoDoc document, Func<IO<Mounted>, IO<Mounted>> finish)
        : base(() => finish(HostedView.Opened(TSelf.Definition, new RowScope(TSelf.Definition.Identity, Some(document), new CommitMode.Immediate())))) { }

    public string HelpUrl => HostedView.HelpUrl(TSelf.Definition);
}
