using System.Linq.Expressions;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parallel;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.Types.Linguistic;
using Grasshopper2.Types.Numeric;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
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

public sealed record Iteration<TInput>(TInput Input) where TInput : notnull;

public readonly union PortData<T>(Pear<T>, Twig<T>, Tree<T>) where T : notnull;

public sealed record Once<T>(T Value) where T : notnull;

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

internal sealed class IterationWrites {
    private readonly Atom<(Option<Seq<Action>> Writes, Seq<Action> Notices)> _pending = Atom((Some(Seq<Action>()), Seq<Action>()));

    internal Seq<Action> Results => _pending.Value switch { (var writes, var notices) => notices + writes.IfNone([]) };

    internal Unit Add(Action write) => ignore(_pending.Swap(held => held with { Writes = held.Writes.Map(writes => writes.Add(write)) }));

    internal Unit Notify(Action send) => ignore(_pending.Swap(held => held with { Notices = held.Notices.Add(send) }));

    internal Unit Reject() => ignore(_pending.Swap(static held => held with { Writes = None }));
}

internal sealed class ComponentRun(Solution solution, EnvIO environment, Option<RhinoDoc> document, Component owner, PortSet ports) {
    private readonly Lazy<ParameterLayout> _layout = new(() => new(owner, ports));
    private volatile Fin<Unit> _status = unit;
    private HashMap<Widgets.WidgetInstances, Seq<object>> _widgets;
    private Seq<IterationPreview> _previews;
    private Seq<(int Iteration, string Text)> _labels;
    private HashMap<int, Paths> _paths;

    internal EnvIO Environment { get; } = environment;
    internal Option<RhinoDoc> Document { get; } = document;
    internal Option<(LengthUnit Units, double Absolute, double Relative, double Angle)> Units { get; init; }
    internal Option<Widgets.PoseFrame> Frame { get; init; }
    internal Option<AnimationFrame> Animation { get; init; }
    internal Option<KeptGeneration> Kept { get; private set; }
    internal ImmutableArray<IterationWrites> Writes { get; private set; } = [];
    internal bool Ready => _status.IsSucc;
    internal ParameterLayout Layout => _layout.Value;

    internal ITree Shaped(int index, ITree tree) => _paths.Find(index).Map(tree.WithPaths).IfNone(tree);

    internal Unit Kept(int index, Paths paths) => ignore(_paths = _paths.AddOrUpdate(index, paths));

    internal Unit Labelled(int iteration, string text) => ignore(_labels = _labels.Add((iteration, text)));

    internal void Stage(Widgets.WidgetInstances source, object row)
        => _widgets = _widgets.AddOrUpdate(source, _widgets.Find(source).IfNone([]).Add(row));

    internal void Stage(IterationPreview preview) => _previews = _previews.Add(preview);

    internal SolutionData Publish(SolutionData computed, Action<string> label) {
        solution.Token.ThrowIfCancellationRequested();
        Fin<Unit> status = _status;
        SolutionData result = status.Match(Succ: _ => Accepted(computed), Fail: error => Discarded(computed, error));
        _ = Document.Iter(model => result.CustomData.Set(nameof(ComponentRun), model.RuntimeSerialNumber));
        _ = Conversions.Present(owner.State.RelevantId == solution.Id, status).Iter(outcome => label(outcome.IsFail ? ""
            : string.Join(", ", _labels.OrderBy(static entry => entry.Iteration).Select(static entry => entry.Text).Distinct(StringComparer.Ordinal))));
        return result;
    }

    private SolutionData Accepted(SolutionData result) {
        _ = Some(_widgets).Filter(static rows => !rows.IsEmpty).Iter(rows => result.CustomData.Set(nameof(Widgets.WidgetInstances), rows));
        _ = Some(_previews).Filter(static rows => !rows.IsEmpty)
            .Iter(rows => result.CustomData.Set(nameof(IterationPreview), toSeq(rows.OrderBy(static row => row.Index)).Strict()));
        return result;
    }

    private SolutionData Discarded(SolutionData computed, Error error) {
        SolutionData result = SolutionData.Empty(solution.Id);
        result.Duration = computed.Duration;
        result.AddMessages(computed.Messages);
        result.CustomData.Set(nameof(Ready), value: false);
        _ = Layout.Inputs.Iter(input => result.SetTree(input.InstanceId, computed.Tree(input.InstanceId)));
        _ = Layout.Outputs.Iter(output => result.SetTree(output.InstanceId,
            computed.Tree(output.InstanceId) is { } tree ? tree.WithoutPaths(tree.Paths) : Garden.ITreeEmpty()));
        _ = SolveNotice.Of(error).Choose(notice => notice.Native(solution.Id)).Iter(result.AddMessage);
        return result;
    }

    internal Fin<T> Step<T>(Func<IO<T>> phase)
        => Admitted(() => Session.Run(IO.lift(phase).Flatten().Scoped(Some(Environment))));

    internal Unit Prepare(int count, Option<KeptGeneration> kept) {
        (Writes, Kept) = ([.. Enumerable.Range(0, count).Select(static _ => new IterationWrites())], kept);
        return unit;
    }

    internal Unit Commit() {
        ImmutableArray<IterationWrites> batches = Writes;
        Writes = [];
        return ignore(Admitted(() => Try.lift(() => toSeq(batches).Bind(static batch => batch.Results).Iter(write => {
            solution.Token.ThrowIfCancellationRequested();
            write();
        })).Run()));
    }

    private Fin<T> Admitted<T>(Func<Fin<T>> apply)
        => _status.Bind(_ => apply().MapFail(error => {
            _status = error;
            _ = Conversions.Present(SolveNotice.Cancels(error), solution).Iter(static current => current.Cancel());
            return error;
        }));
}

public sealed class Solving : IProgress<double> {
    private readonly ComponentHost _host;
    private readonly ComponentRun _run;

    public IDataAccess Access { get; }

    internal EnvIO Environment { get; }

    public Seq<Solving> Iterations { get; internal init; } = [];

    internal Solving(ComponentHost host, ComponentRun run, IDataAccess access, EnvIO environment) => (_host, _run, Access, Environment) = (host, run, access, environment);

    internal Seq<Solving> Rows => Iterations.IsEmpty ? [this] : Iterations;

    internal Solving Over(Seq<Solving> rows) => Iterations.IsEmpty ? this : new(_host, _run, rows[0].Access, Environment) { Iterations = rows };

    private IterationWrites Writes => _run.Writes[Index];

    public int Index => Access.Index;

    public int Count => Access.Iterations;

    public Component Owner => _host.Owner;

    public Option<RhinoDoc> Document => _run.Document;

    public CancellationToken Token => Environment.Token;

    internal PortSet Ports => _host.Ports;

    internal Option<Widgets.PoseFrame> Frame => _run.Frame;

    public Option<AnimationFrame> Animation => _run.Animation;

    public Option<NodaTime.Duration> Playback => Animation.Map(static frame => frame.Time);

    internal HashMap<string, Widgets.WidgetInstances> Widgets => _host.Widgets;

    internal ParameterLayout Layout => _run.Layout;

    internal bool Finishes => Access.Solution is not { Mode: SolutionMode.Regular, Document.State: DocumentState.Active } || Animation.IsSome;

    // --- [PORTS]

    public IO<Option<PortData<T>>> Data<T>(Port<T> input) where T : notnull
        => IO.lift(() => Ports.Bound(Side.Input, input).Read(this).Bind(Fin<Option<PortData<T>>> (value) => value switch {
            null => Option<PortData<T>>.None,
            Pear<T> pear => Some<PortData<T>>(pear),
            Twig<T> twig => Some<PortData<T>>(twig),
            Tree<T> tree => Some<PortData<T>>(tree),
            _ => Fault.Of(RhinoReason.Mismatched, (input.Key, value.GetType())),
        }));

    public IO<T> Read<T>(Port<T> input) where T : notnull
        => IO.lift(() => Ports.Bound(Side.Input, input).Read(this).Bind(value => Conversions.Cast<Pear<T>>(value, input.Key)).Map(static pear => pear.Item));

    public IO<Unit> Write<T>(Port<T> output, T item) where T : notnull => IO.lift(() => Assigned(output, item));

    public IO<Unit> Write<T>(Port<T> output, PortData<T> data) where T : notnull => IO.lift(() => Assigned(output, data.Value));

    internal Fin<Unit> Assigned(Port port, object? value) {
        Port bound = Ports.Bound(Side.Output, port);
        return Layout.Located(bound, Side.Output).Bind(index => bound.Codec.Write(this, index, bound, value));
    }

    public IO<Unit> Show(Preview preview)
        => IO.lift(() => Fault.Unless(Ports.HasPreview, RhinoReason.Unsupported, nameof(PortSet.HasPreview)).Map(_ => Shown(preview, None, None)));

    internal Option<T> Pinned<T>(Guid id) where T : notnull => Conversions.Present(Access.GetItem(id, out T value), value) || Pinned<T>(Owner, id);

    internal static Option<T> Pinned<T>(Component owner, Guid id) where T : notnull {
        owner.Pins.GetPin(id, out IParameter pin);
        return Optional(pin as IParameter<T>).Bind(static parameter => toSeq(parameter.PersistentData.NonNullItems).Head)
            || Optional(pin as IDefaultPin<T>).Map(static defaults => defaults.Fallback);
    }

    // --- [READING]

    public bool Changed(LambdaExpression member)
        => Ports.Select(member, Side.Input)
            .Exists(port => Layout.Inlets(port).Exists(Access.HasInputChanged));

    internal Fin<Conditions> Conditions => Tolerance.Map(tolerances => new Conditions(tolerances) { Progress = Some(Progress) });

    internal Fin<Tolerances> Tolerance
        => from size in Measured<double>(AbsoluteTolerancePin.Id, identity, _run.Units.Map(static units => units.Absolute))
           from fraction in Measured<double>(RelativeTolerancePin.Id, identity, _run.Units.Map(static units => units.Relative))
           from rotation in Measured<Angle>(AngularTolerancePin.Id, static turn => turn.Radians, _run.Units.Map(static units => units.Angle))
           from validated in Tolerances.Validated(size, fraction, rotation)
           select validated;

    private Fin<double> Measured<T>(Guid pin, Func<T, double> read, Option<double> fallback) where T : struct
        => (Conversions.Present(Access.GetItem(pin, out T value), value).Map(read).Filter(static amount => amount is not < 0d) || fallback)
            .ToFin(Fault.Of(RhinoReason.Unavailable, pin));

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

    void IProgress<double>.Report(double value)
        => _ = Conversions.Present(value)
            .Filter(_ => !Token.IsCancellationRequested)
            .Map(static fraction => (int)double.Round(double.Clamp(fraction, 0d, 1d) * 100d, MidpointRounding.ToEven))
            .Iter(Iterations.IsEmpty ? Access.SetProgress : _host.Owner.SetProgressPercentage);

    // --- [EFFECTS]

    internal Unit Write(Action write) => Writes.Add(write);

    internal Unit Written(int index, ITree tree)
        => Write(Count switch {
            1 => () => {
                Access.SetTree(index, tree);
                _ = _run.Kept(index, tree.Paths);
            },
            _ => () => Access.SetTree(index, tree),
        });

    internal Unit Publish<T>(Widgets.WidgetInstances<T> source, Widgets.Instance<T> row) where T : notnull => Write(() => _run.Stage(source, row));

    internal Unit Shown(Preview preview, Option<Port> output, Option<MetaData> meta)
        => Write(() => _run.Stage(new IterationPreview(Index, preview, meta.IfNone(MetaData.Empty),
            output.Bind(port => Layout.Located(Ports.Bound(Side.Output, port), Side.Output).ToOption()).Map(index => Layout.Outputs[index].InstanceId), Playback)));

    internal Unit Solved(Func<Seq<int>, Fin<IterationResult>> solve)
        => _run.Kept.Match(
            Some: kept => kept.Answer(Rows, solve),
            None: () => solve(toSeq(Enumerable.Range(0, Rows.Count)).Strict()).Match(
                Succ: result => Rows.Map(static (at, place) => (At: at, Place: place)).Iter(row => ignore(row.At.Finished(() => result.Row(row.Place).Bind(held => held.Write(row.At))))),
                Fail: error => Rejected(Rows, error)));

    internal Unit Finished(Func<Fin<Unit>> solve) => Try.lift(solve).Run().IfFail(error => Rejected(Rows, error));

    internal static Unit Rejected(Seq<Solving> rows, Error error, MessageLevel absent = MessageLevel.Error)
        => SolveNotice.Cancels(error)
            ? SolveNotice.Reported(rows[0].Access, error, absent)
            : rows.Iter(static row => ignore(row.Writes.Reject())).Return(rows[0].Writes.Notify(() => SolveNotice.Reported(rows[0].Access, error, absent)));

    public IO<Unit> Notify(params Seq<SolveNotice> notices)
        => when(notices.Exists(static notice => notice.Level is MessageLevel.Error), IO.lift(() => Rows.Iter(static row => ignore(row.Writes.Reject())))).As()
            >> IO.lift(() => Writes.Notify(() => notices.Iter(notice => notice.Sent(Access))));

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
