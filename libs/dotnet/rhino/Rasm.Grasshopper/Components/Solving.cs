using System.Collections.Generic;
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
    private List<Action>? _writes;
    private volatile bool _hasErrors;

    internal Unit Add(Action write) {
        List<Action> writes = LazyInitializer.EnsureInitialized(ref _writes);
        lock (writes) writes.Add(write);
        return unit;
    }

    internal void Reject() => _hasErrors = true;

    internal Unit Commit(CancellationToken token) {
        token.ThrowIfCancellationRequested();
        return _hasErrors || _writes is null ? unit : toSeq(_writes).Iter(static write => write());
    }
}

internal sealed class ComponentRun(Solution solution, EnvIO environment, Option<RhinoDoc> document) {
    private readonly Lazy<Option<(LengthUnit Units, double Absolute, double Relative, double Angle)>> _units = new(() => document.Map(static model =>
        (model.ModelUnits, model.ModelAbsoluteTolerance, model.ModelRelativeTolerance, model.ModelAngleToleranceRadians)));

    internal EnvIO Environment { get; } = environment;
    internal Option<RhinoDoc> Document { get; } = document;
    internal Option<(LengthUnit Units, double Absolute, double Relative, double Angle)> Units => _units.Value;
    internal Option<Widgets.PoseFrame> Frame { get; init; }
    internal Option<AnimationFrame> Animation { get; init; }
    internal Fin<Unit> Ready { get; set; } = unit;
    internal HashMap<(Side Side, Name Key), int> Indices { get; set; }
    internal HashMap<Name, Seq<int>> Series { get; set; }
    internal HashMap<int, Port> Outputs { get; set; }
    internal Atom<Seq<(int Iteration, string Text)>> Labels { get; } = Atom(Seq<(int, string)>());
    internal Atom<HashMap<int, Paths>> OutputPaths { get; } = Atom(HashMap<int, Paths>());
    internal FleetingCustomData Published { get; } = new();
    internal Seq<Message> Notices { get; private set; }

    internal Fin<T> Run<T>(Func<IO<T>> phase) => Session.Run(IO.lift(phase).Flatten().Scoped(Some(Environment)))
        .MapFail(error => {
            if (error.IsCancellation || error.Is(Errors.Cancelled)) solution.Cancel();
            Notices += SolveNotice.Of(error).Choose(notice => notice.Native(solution.Id));
            return error;
        });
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
        => Write(() => {
            Access.SetTree(index, tree);
            if (Count is 1) _ = _run.OutputPaths.Swap(paths => paths.AddOrUpdate(index, tree.Paths));
        });

    internal Unit Publish(object row) => Write(() => _run.Published.Add(row));

    internal Unit Preview(Action<DisplayBag, CancellationToken> draw) => Publish(new IterationPreview(Index, draw));

    internal Unit Commit() => _writes.Commit(Token);

    internal Option<T> Pinned<T>(Guid id) where T : notnull
        => Conversions.Present(Access.GetItem(id, out T value), value).Match(
            Some: static held => Some(held),
            None: () => {
                _host.Owner.Pins.GetPin(id, out IParameter pin);
                return Optional(pin as IParameter<T>).Bind(static parameter => toSeq(parameter.PersistentData.NonNullItems).Head)
                    || Optional(pin as IDefaultPin<T>).Map(static defaults => defaults.Fallback);
            });

    // --- [READS]

    public bool Changed(LambdaExpression member)
        => Ports.Inputs.Filter(PortSet.Matching(member))
            .Exists(port => port.Placement is Placement.Repeated
                ? Repeated(port.Key).Exists(Access.HasInputChanged)
                : Located(port, Side.Input).Exists(Access.HasInputChanged));

    internal Fin<Conditions> Conditions
        => from tolerances in Tolerance
           select new Conditions(tolerances) { Progress = Some(Progress) };

    internal Fin<Tolerances> Tolerance {
        get {
            Option<double> absolute = Conversions.Present(Access.GetItem(AbsoluteTolerancePin.Id, out double length) && length is not < 0d, length);
            Option<double> relative = Conversions.Present(Access.GetItem(RelativeTolerancePin.Id, out double ratio) && ratio is not < 0d, ratio);
            Option<double> angle = Conversions.Present(Access.GetItem(AngularTolerancePin.Id, out Angle turn) && turn.Radians is not < 0d, turn.Radians);
            return from size in (absolute || _run.Units.Map(static units => units.Absolute)).ToFin(Fault.Of(RhinoReason.Unavailable, AbsoluteTolerancePin.Id))
                   from fraction in (relative || _run.Units.Map(static units => units.Relative)).ToFin(Fault.Of(RhinoReason.Unavailable, RelativeTolerancePin.Id))
                   from rotation in (angle || _run.Units.Map(static units => units.Angle)).ToFin(Fault.Of(RhinoReason.Unavailable, AngularTolerancePin.Id))
                   from validated in Tolerances.Validated(size, fraction, rotation)
                   select validated;
        }
    }

    internal Fin<LengthUnit> Length {
        get {
            if (!Access.GetItem(UnitSystemPin.Id, out Grasshopper2.Parameters.Standard.UnitSystem units) || units is null)
                return _run.Units.Map(static model => model.Units).ToFin(Fault.Of(RhinoReason.Unavailable, UnitSystemPin.Id));

            Fin<LengthUnit> stated = units.System switch {
                Rhino.UnitSystem.CustomUnits => _run.Units.Map(static model => model.Units)
                    .Filter(static length => LengthUnit.IsCustom(in length)).ToFin(Fault.Of(RhinoReason.Unavailable, units)),
                _ => LengthUnit.FromKnownUnitSystem(units.System),
            };
            return stated.Bind(length => units.Factor is 1d
                ? length
                : Try.lift(() => LengthUnit.FromCustomUnitSystem(units.ToString(), units.Factor * LengthUnit.Scale(in length, in LengthUnit.Meters)))
                    .Run().MapFail(error => Fault.Of(RhinoReason.OutOfRange, units, inner: error)));
        }
    }

    internal Language Language => Access.GetLanguage(out Language language) ? language : Language.Invariant;

    internal IProgress<double> Progress => this;

    void IProgress<double>.Report(double value) {
        if (!double.IsFinite(value) || Token.IsCancellationRequested)
            return;

        int percentage = (int)double.Round(double.Clamp(value, 0d, 1d) * 100d, MidpointRounding.ToEven);
        if (Iterations.IsEmpty)
            Access.SetProgress(percentage);
        else
            _host.Owner.SetProgressPercentage(percentage);
    }

    // --- [EFFECTS]

    public IO<Unit> Notify(params Seq<SolveNotice> notices) => IO.lift(() => notices.Iter(notice => {
        if (notice.Level is MessageLevel.Error) _writes.Reject();
        _ = notice.Sent(Access);
    }));

    public IO<Unit> Label(string text) => IO.lift(() => Write(() => _ = _run.Labels.Swap(held => held.Add((Index, text)))));

    public static IO<Seq<TOut>> Each<T, TOut>(Seq<T> items, Func<T, IO<TOut>> body)
        => IO.lift(env => {
            Fin<TOut>[] slots = new Fin<TOut>[items.Count];
            ParallelBudget.For(0, slots.Length, env.Token, index => slots[index] = IO.lift(() => body(items[index])).Flatten().RunSafe(env)
                .MapFail(error => error.IsCancellation || error.Is(Errors.Cancelled) ? error : Fault.Of(RhinoReason.Failed, typeof(T), index, error)));
            env.Token.ThrowIfCancellationRequested();
            return toSeq(slots).Traverse(static slot => slot).As();
        });
}
