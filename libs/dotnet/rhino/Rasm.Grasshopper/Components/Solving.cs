using System.Linq.Expressions;
using Grasshopper2.Components;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parallel;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.Types.Linguistic;
using Grasshopper2.Types.Numeric;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Ports;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;

namespace Rasm.Grasshopper.Components;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Iteration<TInput>(TInput Input, Solving At) where TInput : notnull;

public sealed record Once<T>(T Value) where T : notnull;

public sealed record Pinned<TPin, T>(Option<T> Value) where TPin : Pin<T>, new() where T : notnull;

public sealed record Indexing(Seq<int> Values, IndexModifier Modifier) {
    public Fin<Seq<int>> Within(int limit)
        => Values
            .Map(value => (Value: value, Mapped: Modifier.Map(value, limit)))
            .Traverse(row => Conversions.Within(row.Mapped, limit).Map(_ => row.Mapped).MapFail(_ => Fault.Of(RhinoReason.OutOfRange, (row.Value, Modifier, limit))))
            .As();
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Solving {

    // --- [STATE]

    private readonly Atom<Seq<string>> _labels;

    internal Solving(IDataAccess access, IDocumentObject owner, PortSet ports, Option<RhinoDoc> document, Atom<Seq<string>> labels, CancellationToken token)
        => (Access, Owner, Ports, Document, _labels, Token) = (access, owner, ports, document, labels, token);

    public int Index => Access.Index;

    public int Count => Access.Iterations;

    public IDocumentObject Owner { get; }

    public Option<RhinoDoc> Document { get; }

    public CancellationToken Token { get; }

    public IDataAccess Access { get; }

    internal PortSet Ports { get; }

    internal Seq<Solving> Iterations { get; init; } = [];

    internal HashMap<string, WidgetInstances> Widgets { get; init; }

    internal Fin<int> Located(Port port, Side side)
        => Conversions.Cast<Component>(Owner, Owner.InstanceId)
            .Bind(component => Wire.Found(component, side, port.Key).Map(static row => row.Index).ToFin(Fault.Of(RhinoReason.Missing, (port.Key, side))));

    internal Seq<int> Repeated(GrasshopperIO.Name key)
        => Conversions.Cast<Component>(Owner, Owner.InstanceId).ToSeq()
            .Bind(component => toSeq(component.Parameters.Inputs).Map(static (parameter, index) => (Parameter: parameter, Index: index)))
            .Filter(row => Wire.Repeats(row.Parameter, key))
            .Map(static row => row.Index)
            .Strict();

    internal Option<T> Pinned<T>(Guid id) where T : notnull
        => Conversions.Present(Access.GetItem(id, out T value), value)
            || (Owner is IPinCushion cushion ? Valued<T>(cushion.Pins, id) : None);

    private static Option<T> Valued<T>(Pins pins, Guid id) where T : notnull {
        pins.GetPin(id, out IParameter pin);
        return pin is IValuePin<T> valued ? Some(valued.Value) : None;
    }

    internal object? Kept<T>(string key, Once<T> value) where T : notnull {
        Access.CustomData.Set(key, value);
        return value;
    }

    // --- [READS]

    public bool Changed<TOwner, TMember>(Expression<Func<TOwner, TMember>> member)
        => Ports.Inputs
            .Filter(port => PortSet.Matches(port.Key, PortSet.Keyed(member)))
            .Exists(port => Located(port, Side.Input).Exists(Access.HasInputChanged));

    internal Fin<Conditions> Conditions
        => from tolerances in Tolerance
           select new Conditions(tolerances) { Progress = Some<IProgress<double>>(Progress) };

    internal Fin<Tolerances> Tolerance
        => (Access.GetTolerance(out double absolute, out double relative), Access.GetTolerance(out Angle angle)) switch {
            (true, _) => Tolerances.Validated(absolute, relative, angle.Radians),
            (false, _) => (Conversions.Present(relative) || Document.Map(static document => document.ModelRelativeTolerance))
                .ToFin(Fault.Of(RhinoReason.Missing, nameof(relative)))
                .Bind(held => Tolerances.Validated(absolute, held, angle.Radians)),
        };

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

    internal IProgress<double> Progress => new Progress<double>(share => Access.SetProgress((int)double.Round(double.Clamp(share, 0d, 1d) * 100d, MidpointRounding.ToEven)));

    // --- [EFFECTS]

    public IO<Unit> Notify(params Seq<SolveNotice> notices) => IO.lift(() => notices.Iter(notice => notice.Sent(Access)));

    public IO<Unit> Label(string text) => _labels.SwapIO(held => held.Add(text)).Map(static _ => unit);

    public static IO<Seq<TOut>> Each<T, TOut>(Seq<T> items, Func<T, IO<TOut>> body) => IO.env.Bind(env => IO.lift(() => Ran(items, body, env)));

    private static Fin<Seq<TOut>> Ran<T, TOut>(Seq<T> items, Func<T, IO<TOut>> body, EnvIO env) {
        Fin<TOut>[] slots = new Fin<TOut>[items.Count];
        ParallelBudget.For(0, items.Count, env.Token, index => slots[index] = body(items[index]).RunSafe(env));
        return toSeq(slots).Map(static (slot, index) => slot.MapFail(error => Fault.Of(RhinoReason.Failed, typeof(T), index, error))).Traverse(static slot => slot).As();
    }
}
