using System.Linq.Expressions;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parallel;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.Types.Linguistic;
using Grasshopper2.Types.Numeric;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Ports;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IPinned {
    public Guid Id { get; }
    public object Read(Solving at);
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Iteration<TInput>(TInput Input, Solving At) where TInput : notnull;

public sealed record Once<T>(T Value) where T : notnull;

public sealed record Previewed<T>(T Value, Action<DisplayBag, CancellationToken> Draw) where T : notnull;

public sealed record Pinned<TPin, T>(Option<T> Value) : IPinned where TPin : Pin<T>, new() where T : notnull {
    private static readonly Guid s_id = new TPin().PinTypeId;

    Guid IPinned.Id => s_id;

    object IPinned.Read(Solving at) => new Pinned<TPin, T>(at.Pinned<T>(s_id));
}

public sealed record Indexing(Seq<int> Values, IndexModifier Modifier) {
    public Fin<Seq<int>> Within(int limit)
        => Fault.Unless(limit > 0 || (limit is 0 && Values.IsEmpty), RhinoReason.OutOfRange, limit)
            .Bind(_ => Values.Map(value => (Value: value, Mapped: (Modifier is IndexModifier.Ping && limit is 1 ? IndexModifier.Clip : Modifier).Map(value, limit)))
            .Traverse(row => Conversions.Within(row.Mapped, limit).Map(_ => row.Mapped).MapFail(_ => Fault.Of(RhinoReason.OutOfRange, (row.Value, Modifier, limit))))
            .As());
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed record IterationPreview(int Index, Action<DisplayBag, CancellationToken> Draw);

internal sealed class IterationWrites {
    private ImmutableQueue<Action>? _pending = ImmutableQueue<Action>.Empty;

    internal Unit Add(Action write) => ignore(ImmutableInterlocked.Update(ref _pending, static (queue, next) => queue?.Enqueue(next), write));

    internal Unit Reject() => ignore(Interlocked.Exchange(ref _pending, null));

    internal Unit Commit(CancellationToken token) {
        token.ThrowIfCancellationRequested();
        return toSeq(Interlocked.Exchange(ref _pending, null) ?? ImmutableQueue<Action>.Empty).Iter(static write => write());
    }
}

internal sealed class ComponentRun(Solution solution, EnvIO environment, Option<RhinoDoc> document, Component owner, PortSet ports) {
    private readonly Lazy<Option<(LengthUnit Units, double Absolute, double Relative, double Angle)>> _units = new(() => document.Map(static model =>
        (model.ModelUnits, model.ModelAbsoluteTolerance, model.ModelRelativeTolerance, model.ModelAngleToleranceRadians)));
    private readonly Atom<(Fin<Unit> Ready, Seq<Message> Notices)> _phase = Atom((Fin.Succ(unit), Seq<Message>()));
    private readonly Atom<HashMap<Widgets.WidgetInstances, Seq<object>>> _widgets = Atom(HashMap<Widgets.WidgetInstances, Seq<object>>());
    private readonly Atom<Seq<IterationPreview>> _previews = Atom(Seq<IterationPreview>());
    private readonly Atom<Seq<(int Iteration, string Text)>> _labels = Atom(Seq<(int, string)>());
    private readonly Atom<HashMap<int, Paths>> _paths = Atom(HashMap<int, Paths>());

    internal EnvIO Environment { get; } = environment;
    internal Option<RhinoDoc> Document { get; } = document;
    internal Option<(LengthUnit Units, double Absolute, double Relative, double Angle)> Units => _units.Value;
    internal Option<Widgets.PoseFrame> Frame { get; init; }
    internal Option<AnimationFrame> Animation { get; init; }
    internal Fin<Unit> Ready => _phase.Value.Ready;
    internal Seq<Message> Notices => _phase.Value.Notices;
    internal ParameterLayout Layout { get; } = new(owner, ports);

    internal string Caption
        => Ready.IsFail ? string.Empty : string.Join(", ", _labels.Value
            .OrderBy(static entry => entry.Iteration).Select(static entry => entry.Text).Distinct(StringComparer.Ordinal));

    internal ITree Shaped(int index, ITree tree) => _paths.Value.Find(index).Map(tree.WithPaths).IfNone(tree);

    internal Unit Kept(int index, Paths paths) => ignore(_paths.Swap(held => held.AddOrUpdate(index, paths)));

    internal Unit Labelled(int iteration, string text) => ignore(_labels.Swap(held => held.Add((iteration, text))));

    internal void Stage(Widgets.WidgetInstances source, object row)
        => _ = _widgets.Swap(held => held.AddOrUpdate(source, held.Find(source).IfNone([]).Add(row)));

    internal void Preview(IterationPreview preview) => _ = _previews.Swap(held => held.Add(preview));

    internal Unit Publish(FleetingCustomData target) {
        _ = Conversions.Present(!_widgets.Value.IsEmpty, _widgets.Value).Iter(rows => target.Set(nameof(Widgets.WidgetInstances), rows));
        return Conversions.Present(!_previews.Value.IsEmpty, _previews.Value)
            .Iter(rows => target.Set(nameof(IterationPreview), toSeq(rows.OrderBy(static row => row.Index)).Strict()));
    }

    internal Fin<T> Step<T>(Func<IO<T>> phase)
        => Ready.Bind(_ => Session.Run(IO.lift(phase).Flatten().Scoped(Some(Environment))).MapFail(Rejected));

    internal Error Rejected(Error error) {
        _ = Conversions.Present(SolveNotice.Cancels(error), solution).Iter(static current => current.Cancel());
        Seq<Message> notices = SolveNotice.Of(error).Choose(notice => notice.Native(solution.Id)).Strict();
        _ = _phase.Swap(held => (held.Ready.Bind(_ => Fin.Fail<Unit>(error)), held.Notices + notices));
        return error;
    }
}

public sealed class Solving : IProgress<double> {

    // --- [STATE]

    private readonly ComponentHost _host;
    private readonly ComponentRun _run;
    private readonly IterationWrites _writes;

    internal Solving(ComponentHost host, ComponentRun run, IDataAccess access, EnvIO environment, IterationWrites writes)
        => (_host, _run, Access, Environment, _writes) = (host, run, access, environment, writes);

    public int Index => Access.Index;

    public int Count => Access.Iterations;

    public IDocumentObject Owner => _host.Owner;

    public Option<RhinoDoc> Document => _run.Document;

    public CancellationToken Token => Environment.Token;

    public IDataAccess Access { get; }

    internal EnvIO Environment { get; }

    internal PortSet Ports => _host.Ports;

    internal Option<Widgets.PoseFrame> Frame => _run.Frame;

    public Option<AnimationFrame> Animation => _run.Animation;

    public Option<NodaTime.Duration> Playback => Animation.Map(static frame => frame.Time);

    internal Seq<Solving> Iterations { get; init; } = [];

    internal HashMap<string, Widgets.WidgetInstances> Widgets => _host.Widgets;

    internal ParameterLayout Layout => _run.Layout;

    internal Unit Write(Action write) => _writes.Add(write);

    internal Unit Written(int index, ITree tree)
        => Write(Count switch {
            1 => () => {
                Access.SetTree(index, tree);
                _ = _run.Kept(index, tree.Paths);
            },
            _ => () => Access.SetTree(index, tree),
        });

    internal Unit Publish<T>(Widgets.WidgetInstances<T> source, Widgets.Instance<T> row) where T : notnull => Write(() => _run.Stage(source, row));

    internal Unit Preview(Action<DisplayBag, CancellationToken> draw) => Write(() => _run.Preview(new IterationPreview(Index, draw)));

    internal Unit Commit() => ignore(Try.lift(() => _writes.Commit(Token)).Run().MapFail(_run.Rejected));

    internal Option<T> Pinned<T>(Guid id) where T : notnull
        => Conversions.Present(Access.GetItem(id, out T value), value).Match(Some: static held => Some(held), None: () => Pin<T>(id));

    private Option<T> Pin<T>(Guid id) where T : notnull {
        _host.Owner.Pins.GetPin(id, out IParameter pin);
        return Optional(pin as IParameter<T>).Bind(static parameter => toSeq(parameter.PersistentData.NonNullItems).Head)
            || Optional(pin as IDefaultPin<T>).Map(static defaults => defaults.Fallback);
    }

    // --- [READS]

    public bool Changed(LambdaExpression member)
        => Ports.Inputs.Filter(PortSet.Matching(member))
            .Exists(port => port.Placement is Placement.Repeated
                ? Layout.Repeated(port.Key).Exists(Access.HasInputChanged)
                : Layout.Located(port, Side.Input).Exists(Access.HasInputChanged));

    internal Fin<Conditions> Conditions
        => from tolerances in Tolerance
           select new Conditions(tolerances) { Progress = Some(Progress) };

    internal Fin<Tolerances> Tolerance
        => from size in (Measured(AbsoluteTolerancePin.Id) || _run.Units.Map(static units => units.Absolute))
               .ToFin(Fault.Of(RhinoReason.Unavailable, AbsoluteTolerancePin.Id))
           from fraction in (Measured(RelativeTolerancePin.Id) || _run.Units.Map(static units => units.Relative))
               .ToFin(Fault.Of(RhinoReason.Unavailable, RelativeTolerancePin.Id))
           from rotation in (Turned || _run.Units.Map(static units => units.Angle))
               .ToFin(Fault.Of(RhinoReason.Unavailable, AngularTolerancePin.Id))
           from validated in Tolerances.Validated(size, fraction, rotation)
           select validated;

    private Option<double> Measured(Guid pin) => Conversions.Present(Access.GetItem(pin, out double value) && value is not < 0d, value);

    private Option<double> Turned => Conversions.Present(Access.GetItem(AngularTolerancePin.Id, out Angle turn) && turn.Radians is not < 0d, turn.Radians);

    internal Fin<LengthUnit> Length
        => Access.GetItem(UnitSystemPin.Id, out Grasshopper2.Parameters.Standard.UnitSystem units) && units is not null
            ? Stated(units)
            : ModelLength.ToFin(Fault.Of(RhinoReason.Unavailable, UnitSystemPin.Id));

    private Option<LengthUnit> ModelLength => _run.Units.Map(static model => model.Units);

    private Fin<LengthUnit> Stated(Grasshopper2.Parameters.Standard.UnitSystem units)
        => (units.System is Rhino.UnitSystem.CustomUnits
                ? ModelLength.Filter(static length => LengthUnit.IsCustom(in length)).ToFin(Fault.Of(RhinoReason.Unavailable, units))
                : LengthUnit.FromKnownUnitSystem(units.System))
            .Bind(length => units.Factor is 1d
                ? length
                : Try.lift(() => LengthUnit.FromCustomUnitSystem(units.ToString(), units.Factor * LengthUnit.Scale(in length, in LengthUnit.Meters)))
                    .Run().MapFail(error => Fault.Of(RhinoReason.OutOfRange, units, inner: error)));

    internal Language Language => Access.GetLanguage(out Language language) ? language : Language.Invariant;

    internal IProgress<double> Progress => this;

    private Action<int> Progressed
        => Iterations.IsEmpty ? percent => Access.SetProgress(percent) : percent => _host.Owner.SetProgressPercentage(percent);

    void IProgress<double>.Report(double value)
        => _ = Conversions.Present(value)
            .Filter(_ => !Token.IsCancellationRequested)
            .Map(static fraction => (int)double.Round(double.Clamp(fraction, 0d, 1d) * 100d, MidpointRounding.ToEven))
            .Iter(Progressed);

    // --- [EFFECTS]

    public IO<Unit> Notify(params Seq<SolveNotice> notices)
        => when(notices.Exists(static notice => notice.Level is MessageLevel.Error), IO.lift(_writes.Reject)).As()
            >> IO.lift(() => notices.Iter(notice => notice.Sent(Access)));

    public IO<Unit> Label(string text) => IO.lift(() => Write(() => _run.Labelled(Index, text)));

    public static IO<Seq<TOut>> Each<T, TOut>(Seq<T> items, Func<T, IO<TOut>> body)
        => IO.lift(env => {
            Fin<TOut>[] slots = new Fin<TOut>[items.Count];
            ParallelBudget.For(0, slots.Length, env.Token, index => slots[index] = IO.lift(() => body(items[index])).Flatten().RunSafe(env)
                .MapFail(error => SolveNotice.Cancels(error) ? error : Fault.Of(RhinoReason.Failed, typeof(T), index, error)));
            env.Token.ThrowIfCancellationRequested();
            return toSeq(slots).Traverse(static slot => slot).As();
        });
}
