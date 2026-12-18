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
using GrasshopperIO;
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
    private readonly Atom<Option<Seq<Action>>> _pending = Atom(Some(Seq<Action>()));

    internal Unit Add(Action write) => ignore(_pending.Swap(held => held.Map(writes => writes.Add(write))));

    internal Unit Reject() => ignore(_pending.Swap(static _ => None));

    internal Unit Commit(CancellationToken token) {
        token.ThrowIfCancellationRequested();
        return _pending.Value.Iter(static writes => writes.Iter(static write => write()));
    }
}

internal sealed class ComponentRun(Solution solution, EnvIO environment, Option<RhinoDoc> document, Component owner, PortSet ports) {
    private readonly Lazy<Option<(LengthUnit Units, double Absolute, double Relative, double Angle)>> _units = new(() => document.Map(static model =>
        (model.ModelUnits, model.ModelAbsoluteTolerance, model.ModelRelativeTolerance, model.ModelAngleToleranceRadians)));
    private readonly Lazy<(HashMap<(Side Side, Name Key), int> Indices, HashMap<Name, Seq<int>> Series, HashMap<int, Port> Outputs)> _layout =
        new(() => Laid(owner, ports));
    private readonly Atom<Fin<Unit>> _ready = Atom(Fin.Succ(unit));
    private readonly Atom<Seq<Message>> _notices = Atom(Seq<Message>());
    private readonly Atom<Seq<(int Iteration, string Text)>> _labels = Atom(Seq<(int, string)>());
    private readonly Atom<HashMap<int, Paths>> _paths = Atom(HashMap<int, Paths>());

    internal EnvIO Environment { get; } = environment;
    internal Option<RhinoDoc> Document { get; } = document;
    internal Option<(LengthUnit Units, double Absolute, double Relative, double Angle)> Units => _units.Value;
    internal Option<Widgets.PoseFrame> Frame { get; init; }
    internal Option<AnimationFrame> Animation { get; init; }
    internal FleetingCustomData Published { get; } = new();
    internal Fin<Unit> Ready => _ready.Value;
    internal Seq<Message> Notices => _notices.Value;
    internal HashMap<(Side Side, Name Key), int> Indices => _layout.Value.Indices;
    internal HashMap<Name, Seq<int>> Series => _layout.Value.Series;
    internal HashMap<int, Port> Outputs => _layout.Value.Outputs;

    internal string Caption
        => Ready.IsFail ? string.Empty : string.Join(", ", _labels.Value
            .OrderBy(static entry => entry.Iteration).Select(static entry => entry.Text).Distinct(StringComparer.Ordinal));

    internal ITree Shaped(int index, ITree tree) => _paths.Value.Find(index).Map(tree.WithPaths).IfNone(tree);

    internal Unit Kept(int index, Paths paths) => ignore(_paths.Swap(held => held.AddOrUpdate(index, paths)));

    internal Unit Labelled(int iteration, string text) => ignore(_labels.Swap(held => held.Add((iteration, text))));

    internal Fin<T> Step<T>(Func<IO<T>> phase) {
        Fin<T> stepped = Ready.Bind(_ => Run(phase));
        _ = _ready.Swap(ready => ready.Bind(_ => stepped.Map(static _ => unit)));
        return stepped;
    }

    private Fin<T> Run<T>(Func<IO<T>> phase)
        => Session.Run(IO.lift(phase).Flatten().Scoped(Some(Environment)) | @catch(error => Noted<T>(error)));

    private IO<T> Noted<T>(Error error)
        => when(SolveNotice.Cancels(error), IO.lift(() => { solution.Cancel(); })).As()
            >> _notices.SwapIO(held => held + SolveNotice.Of(error).Choose(notice => notice.Native(solution.Id))).Map(unit)
            >> IO.fail<T>(error);

    private static (HashMap<(Side Side, Name Key), int> Indices, HashMap<Name, Seq<int>> Series, HashMap<int, Port> Outputs) Laid(Component owner, PortSet ports) {
        Seq<(Name Key, int Index)> inputs = toSeq(owner.Parameters.Inputs).Map(static (parameter, index) => (Wire.Keyed(parameter), index)).Strict();
        HashMap<(Side Side, Name Key), int> indices = toHashMap(inputs.Map<((Side, Name), int)>(static row => ((Side.Input, row.Key), row.Index))
            + toSeq(owner.Parameters.Outputs).Map<((Side, Name), int)>(static (parameter, index) => ((Side.Output, Wire.Keyed(parameter)), index)));
        return (indices,
            toHashMap(toSeq(inputs.Where(static row => row.Key.IsIndexed).GroupBy(static row => row.Key.Label, StringComparer.Ordinal))
                .Map(static group => (new Name(group.Key), toSeq(group.Select(static row => row.Index)).Strict()))),
            toHashMap(ports.Outputs.Choose(port => indices.Find((Side.Output, port.Key)).Map(index => (index, port)))));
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

    internal Fin<int> Located(Port port, Side side) => _run.Indices.Find((side, port.Key)).ToFin(Fault.Of(RhinoReason.Missing, (port.Key, side)));

    internal Seq<int> Repeated(Name key) => _run.Series.Find(key).IfNone([]);

    internal Unit Write(Action write) => _writes.Add(write);

    internal Unit Written(int index, ITree tree)
        => Write(Count switch {
            1 => () => {
                Access.SetTree(index, tree);
                _ = _run.Kept(index, tree.Paths);
            },
            _ => () => Access.SetTree(index, tree),
        });

    internal Unit Publish(object row) => Write(() => _run.Published.Add(row));

    internal Unit Preview(Action<DisplayBag, CancellationToken> draw) => Publish(new IterationPreview(Index, draw));

    internal Unit Commit() => _writes.Commit(Token);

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
                ? Repeated(port.Key).Exists(Access.HasInputChanged)
                : Located(port, Side.Input).Exists(Access.HasInputChanged));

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
