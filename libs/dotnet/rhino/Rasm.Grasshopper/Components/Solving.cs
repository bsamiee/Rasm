using System.Linq.Expressions;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parallel;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.Types.Linguistic;
using Grasshopper2.Types.Numeric;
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

public sealed record Pinned<TPin, T>(Option<T> Value) : IPinned where TPin : Pin<T>, new() where T : notnull {
    private static readonly Guid s_id = new TPin().PinTypeId;

    Guid IPinned.Id => s_id;

    object IPinned.Read(Solving at) => new Pinned<TPin, T>(at.Pinned<T>(s_id));
}

public sealed record Indexing(Seq<int> Values, IndexModifier Modifier) {
    public Fin<Seq<int>> Within(int limit)
        => Fault.Unless(limit > 0 || (limit is 0 && Values.IsEmpty), RhinoReason.OutOfRange, limit)
            .Bind(_ => Values.Map(value => (Value: value, Mapped: Modifier.Map(value, limit)))
            .Traverse(row => Conversions.Within(row.Mapped, limit).Map(_ => row.Mapped).MapFail(_ => Fault.Of(RhinoReason.OutOfRange, (row.Value, Modifier, limit))))
            .As());
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Solving : IProgress<double> {

    // --- [STATE]

    private readonly ComponentHost _host;

    internal Solving(ComponentHost host, IDataAccess access, EnvIO environment) => (_host, Access, Environment) = (host, access, environment);

    public int Index => Access.Index;

    public int Count => Access.Iterations;

    public IDocumentObject Owner => _host.Owner;

    public Option<RhinoDoc> Document => _host.Document;

    public CancellationToken Token => Environment.Token;

    public IDataAccess Access { get; }

    internal EnvIO Environment { get; }

    internal PortSet Ports => _host.Ports;

    internal Seq<Solving> Iterations { get; init; } = [];

    internal HashMap<string, Widgets.WidgetInstances> Widgets => _host.Widgets;

    internal Fin<int> Located(Port port, Side side) => _host.Indices.Find((side, port.Key)).ToFin(Fault.Of(RhinoReason.Missing, (port.Key, side)));

    internal Seq<int> Repeated(GrasshopperIO.Name key) => _host.Series.Find(key).IfNone([]);

    internal Unit Written(int index, ITree tree) {
        Access.SetTree(index, tree);
        // The stencil prefixes every tree to separate iterations, even when there is only one.
        return Count is 1 ? ignore(_host.OutputPaths.Swap(paths => paths.AddOrUpdate(index, tree.Paths))) : unit;
    }

    internal Option<T> Pinned<T>(Guid id) where T : notnull
        => Conversions.Present(Access.GetItem(id, out T value), value).Match(
            Some: static held => Some(held),
            None: () => {
                _host.Owner.Pins.GetPin(id, out IParameter pin);
                return Optional(pin as IParameter<T>).Bind(static parameter => toSeq(parameter.PersistentData.NonNullItems).Head)
                    || Optional(pin as IDefaultPin<T>).Map(static defaults => defaults.Fallback);
            });

    internal Fin<object?> Once<T>(string key, Func<Fin<T>> read) where T : notnull {
        FleetingCustomData data = Access.CustomData;
        Func<Fin<object?>> result;
        lock (data) {
            _ = data.Get(key, out object? prior);
            result = prior switch {
                Once<T> value => () => value,
                Lazy<Fin<object?>> held => () => held.Value,
                _ => Started(),
            };
        }

        return result();

        Func<Fin<object?>> Started() {
            Lazy<Fin<object?>> computation = new(() => read().Map(object? (item) => {
                Once<T> value = new(item);
                data.Set(key, value);
                return value;
            }));
            data.Set(key, computation);
            return () => computation.Value;
        }
    }

    // --- [READS]

    public bool Changed(LambdaExpression member) {
        Seq<string> chain = PortSet.Chain(member.Body);
        return Ports.Inputs
            .Filter(port => port.Reaches(member.Parameters[0].Type, chain))
            .Exists(port => port.Placement is Placement.Repeated
                ? Repeated(port.Key).Exists(Access.HasInputChanged)
                : Located(port, Side.Input).Exists(Access.HasInputChanged));
    }

    internal Fin<Conditions> Conditions
        => from tolerances in Tolerance
           select new Conditions(tolerances) { Progress = Some(Progress) };

    internal Fin<Tolerances> Tolerance {
        get {
            bool linear = Access.GetTolerance(out double absolute, out double relative);
            double radians = Access.GetTolerance(out Angle angle)
                ? angle.Radians
                : Document.Map(static document => document.ModelAngleToleranceRadians).IfNone(angle.Radians);
            if (linear && Conversions.Present(relative).IsSome)
                return Tolerances.Validated(absolute, relative, radians);

            double distance = linear ? absolute : Document.Map(static document => document.ModelAbsoluteTolerance).IfNone(absolute);
            return (Conversions.Present(Access.GetItem(RelativeTolerancePin.Id, out double pinned), pinned)
                    || Document.Map(static document => document.ModelRelativeTolerance)
                    || Conversions.Present(relative))
                .ToFin(Fault.Of(RhinoReason.Missing, nameof(relative))).Bind(held => Tolerances.Validated(distance, held, radians));
        }
    }

    internal LengthUnit Length {
        get {
            _ = Access.GetUnitSystem(out Grasshopper2.Parameters.Standard.UnitSystem units);
            return LengthUnit.FromKnownUnitSystem(units.System);
        }
    }

    internal Language Language {
        get {
            _ = Access.GetLanguage(out Language language);
            return language;
        }
    }

    internal IProgress<double> Progress => this;

    void IProgress<double>.Report(double value) => Access.SetProgress((int)double.Round(double.Clamp(value, 0d, 1d) * 100d, MidpointRounding.ToEven));

    // --- [EFFECTS]

    public IO<Unit> Notify(params Seq<SolveNotice> notices) => IO.lift(() => notices.Iter(notice => notice.Sent(Access)));

    public IO<Unit> Label(string text) => _host.Labels.SwapIO(held => held.Add(text)).Map(static _ => unit);

    public static IO<Seq<TOut>> Each<T, TOut>(Seq<T> items, Func<T, IO<TOut>> body)
        => IO.lift(env => {
            Fin<TOut>[] slots = new Fin<TOut>[items.Count];
            ParallelBudget.For(0, slots.Length, env.Token, index => slots[index] = body(items[index]).RunSafe(env)
                .MapFail(error => Fault.Of(RhinoReason.Failed, typeof(T), index, error)));
            return toSeq(slots).Traverse(static slot => slot).As();
        });
}
