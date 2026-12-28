using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Traversals;
using Rhino;
using Rhino.Input;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Widgets.Interaction;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record WidgetRequest<TState>(WidgetDefinition<TState> Definition, StateSource<TState> Source) : Request<TState> where TState : notnull {
    public WidgetRequest(WidgetDefinition<TState> definition, TState initial) : this(definition, StateSource.Held(initial)) { }

    public Option<Property<TState>> Holding { get; init; }
    public Option<ViewportTarget> Viewport { get; init; }

    private IO<TState> Now => Source.Read.Bind(static states => IO.lift(states.Head.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState)))));

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<TState, IO<T>> answered)
        => (from store in use(Editing.Store.Open(Source, RhinoQuantities.Of(doc))).OnMainThread
            from shown in Definition.Shown(
                new WidgetSource<TState>.State(Source, new WidgetHost.Overlay { Document = Some(doc) }) { Held = Holding.Map(static value => value.Key) }, doc, store)
            from answer in Holding.Match(Some: value => Held(doc, asked, answered, value, shown, store), None: () => Asking(doc, asked, answered, shown))
            select answer).Bracket();

    // --- [HOLDING]

    private IO<T> Held<T>(RhinoDoc doc, Asked<T> asked, Func<TState, IO<T>> answered, Property<TState> value, ShownWidget shown, Store<TState> store)
        => from view in Viewports.With(doc, Viewport.IfNone(static () => new ViewportTarget.Active()), static active => IO.pure(Some(active.Viewport.Id)))
               | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(Option<Guid>.None))
           from widget in shown.Defined
           from state in store.Now
           let holds = widget.Parts.Choose(part => part.Input is PartInput.Hold hold
               ? hold.Held.Filter(bound => bound.Key == value.Key).Map(bound => (Part: part, Bound: bound, hold.Drag)) : None)
           let target = (holds.Find(row => row.Part.Viewport == view) || holds.Find(static row => row.Part.Viewport.IsNone))
               .IfNone(() => (new WidgetPart(), value.In(state, primary: true), new Drag()))
           from owner in IO.lift(static () => new object())
           let scope = shown.Edits.Map(edits => edits.Scoped(ScalarScope.Still, owner)).IfNone(ScalarScope.Still)
           let feedback = shown.Edits.Bind(edits => edits.Feedback(owner))
           let anchor = target.Part.Anchor(scope)
           let release = shown.Edits.Map(edits => edits.Release(owner).Map(unit)).IfNone(unitIO)
           let accept = new Func<IO<Unit>, IO<Option<T>>>(edit => edit >> store.Now.Bind(next =>
               next.Refused.Find(value.Key).Match(Some: IO.fail<Option<T>>, None: static () => IO.pure(Option<T>.None))))
           let begin = shown.Edits.Map(edits => edits.Started([target.Part], owner)).IfNone(unitIO) >> shown.Together(target.Part.Moved(scope, anchor, EditPhase.Begin))
           let routes = asked.Bind(static result => IO.pure(Some(result)))
           let accepted = routes.Accepts.Values.Exists(static value => value.Result is GetResult.Number) ? routes.Accepts.Values
               : routes.Accepts.Values + target.Bound.Read(new Typing<Option<T>>(target.Bound,
                   number => accept(shown.Together(target.Drag.Entered(scope, target.Bound, number, feedback)))))
           let prompt = routes with { Accepts = routes.Accepts with { Values = accepted } }
           from run in target.Part.Held(doc, scope, PickMoment.Press, shown.Together, feedback: feedback)
               .Bind(held => IO.lift(held.ToFin(Fault.Of(RhinoReason.Missing, value.Key))))
               .Map(held => held.Request.Ask(doc, prompt, pick => accept(held.Commit(pick))))
               | @catch(error => error.Only(RhinoReason.Invalid, RhinoReason.Unavailable, RhinoReason.Unsupported, RhinoReason.Declined, RhinoReason.Missing)
                   && accepted.Exists(static input => input.Result is GetResult.Number), _ =>
                       IO.pure(prompt.Run(doc, static () => new GetNumber(), static (getter, _) => IO.lift(getter.Get), static _ => [])))
           from routed in Holds.While(doc, begin >> run).Ensuring(outcome => outcome is Fin<Option<T>>.Succ({ IsNone: true })
               ? unitIO : shown.Together(target.Part.Moved(scope, anchor, EditPhase.Cancel))).Ensuring(release)
           from answer in routed.Match(Some: IO.pure, None: () => asked.Refused(Now.Bind(answered)))
           select answer;

    private sealed record Typing<T>(Bound Value, Func<double, IO<T>> Accept) : IShapeReader<Seq<AcceptedValue<T>>> {
        public Seq<AcceptedValue<T>> Read<TValue>() where TValue : notnull
            => Value is Bound<TValue> { Settable: true } typed && typed.InBaseCoordinates() is { Domain: Domain<TValue>.Measured domain } basis
                && BoundComponents.For(typed).ToOption().Exists(static codec => codec.Count is 1)
                ? [AcceptedValue.Of(domain, value => IO.lift(() => typed.FromBaseCoordinates(value).Bind(number =>
                    Domain.Number(number).ToFin(Fault.Of(RhinoReason.Unsupported, Value.Key)))).Bind(Accept), basis.Value)]
                : [];
    }

    // --- [ASKING]

    internal IO<TState> Asked(RhinoDoc doc) => Prompt.Of("Press Enter when done", this).Ask(doc);

    private IO<T> Asking<T>(RhinoDoc doc, Asked<T> asked, Func<TState, IO<T>> answered, ShownWidget shown)
        => Monad.recur(unit, _ => Awaiting(doc, asked, answered, shown)).As();

    private IO<Next<Unit, T>> Awaiting<T>(RhinoDoc doc, Asked<T> asked, Func<TState, IO<T>> answered, ShownWidget shown) {
        Asked<IO<Next<Unit, T>>> routes = asked.Bind(static result => IO.pure(IO.pure(Next.Done<Unit, T>(result))));
        return new WindowRequest(WindowShape.Point) { Point = new PointRequest { On = PickMoment.Release } }.Ask(doc, routes with {
            Accepts = routes.Accepts with { Nothing = new NothingEntry<IO<Next<Unit, T>>>(None, IO.pure(asked.Refused(Now.Bind(answered)).Map(Next.Done<Unit, T>))) },
        }, pick => IO.pure(Pressed(doc, shown, pick).Map(static _ => Next.Loop<Unit, T>(unit)))).Bind(identity);
    }

    private static IO<Unit> Pressed(RhinoDoc doc, ShownWidget shown, WindowPick pick)
        => pick.At.Match(Left: window => pick.View.Map(frame => Viewports.With(doc, frame.Viewport, active => {
            System.Drawing.Rectangle port = active.Viewport.Bounds;
            Point2d local = Viewports.ToLocal(port, new Point2d(window.X, window.Y));
            return when(port.Contains(window), shown.Pressed(doc, active.Viewport, new System.Drawing.Point((int)local.X, (int)local.Y))).As();
        })).IfNone(unitIO),
            Right: static _ => unitIO);
}
