using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Hosts;
using Rasm.Traversals;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rhino;
using Rhino.Input;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Widgets.Interaction;

public sealed record WidgetRequest<TState>(WidgetDefinition<TState> Definition, StateSource<TState> Source) : Request<TState> where TState : notnull {
    public WidgetRequest(WidgetDefinition<TState> definition, TState initial) : this(definition, StateSource.Held(initial)) { }

    public Option<Property<TState>> Holding { get; init; }

    private IO<TState> Now => Source.Read.Bind(static states => IO.lift(states.Head.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState)))));

    internal override IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<TState, IO<T>> answered)
        => Definition.Show(new WidgetSource<TState>.State(Source, new WidgetHost.Overlay { Document = Some(doc) }) { Held = Holding.Map(static value => value.Key) })
            .Bind(shown => Holding.Match(Some: value => Held(doc, asked, answered, value, shown), None: () => Asking(doc, asked, answered, shown)))
            .Bracket();

    // --- [HOLDING]

    private IO<T> Held<T>(RhinoDoc doc, Asked<T> asked, Func<TState, IO<T>> answered, Property<TState> value, ShownWidget shown)
        => from widget in shown.Defined
           from target in IO.lift((from part in widget.Parts.Find(part => part.Keyed == Some(value.Key) && part.Input is PartInput.Hold)
                                   from bound in part.Input.Held
                                   select (Part: part, Bound: bound)).ToFin(Fault.Of(RhinoReason.Missing, value.Key)))
           let scope = shown.Edits.Map(edits => edits.Scoped(ScalarScope.Still)).IfNone(ScalarScope.Still)
           from requested in target.Part.Held(doc, scope, PickMoment.Press, shown.Together, feedback: shown.Edits.Bind(static edits => edits.Feedback))
           from held in IO.lift(requested.ToFin(Fault.Of(RhinoReason.Missing, value.Key)))
           let anchor = target.Part.Anchor(scope)
           let advance = Now.Bind(answered)
           from finished in IO.lift(static () => Atom(false))
           let release = shown.Edits.Map(static edits => edits.Released).IfNone(unitIO)
           let completed = release >> finished.SwapIO(static _ => true) >> advance
           let begin = shown.Edits.Map(edits => edits.Started([target.Part])).IfNone(unitIO) >> shown.Together(target.Part.Moved(scope, anchor, EditPhase.Begin))
           let accepted = target.Bound.Read(new Typing<T>(target.Bound, shown.Together, completed))
           from answer in (begin
               >> held.Request.Ask(doc, asked with { Accepts = asked.Accepts with { Values = asked.Accepts.Values + accepted } }, pick => held.Commit(pick) >> completed))
               .Ensuring(unless(IO.lift(() => finished.Value), shown.Together(target.Part.Moved(scope, anchor, EditPhase.Cancel)).Ensuring(release)).As())
           select answer;

    private sealed record Typing<T>(Bound Value, Func<IO<Unit>, IO<Unit>> Together, IO<T> Answered) : IShapeReader<Seq<AcceptedValue<T>>> {
        public Seq<AcceptedValue<T>> Read<TValue>() where TValue : notnull
            => Value is Bound<TValue> typed && typed.InBaseCoordinates() is { Domain: Domain<TValue>.Measured domain } basis
                ? [AcceptedValue.Of(domain, value => Together(basis.Write(EditPhase.Commit, value)) >> Answered, basis.Value)]
                : [];
    }

    // --- [ASKING]

    internal IO<TState> Asked(RhinoDoc doc) => Prompt.Of("Press Enter when done", this).Ask(doc);

    private IO<T> Asking<T>(RhinoDoc doc, Asked<T> asked, Func<TState, IO<T>> answered, ShownWidget shown)
        => asked.Run(
            doc,
            static () => new GetPoint(),
            static (getter, _) => IO.lift(() => getter.AcceptNothing(enable: true)).Map(_ => getter.Get(onMouseUp: false)),
            getter => [
                new Route<T>(GetResult.Nothing, Now.Bind(answered)),
                new Route<T>(GetResult.Point, Optional(getter.View()).ToFin(Fault.Of(RhinoReason.Missing, nameof(GetPoint.View)))
                    .Match(Succ: view => shown.Pressed(doc, view.ActiveViewport, getter.Point2d()), Fail: IO.fail<Unit>)
                    .Bind(_ => Asking(doc, asked, answered, shown))),
            ]);
}

