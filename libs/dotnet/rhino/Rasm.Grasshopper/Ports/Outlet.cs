using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Parameters;
using GrasshopperIO;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Data;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;

namespace Rasm.Grasshopper.Ports;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Outlet(Seq<Port> Ports, Func<Solving, object?, Fin<Unit>> Write) {
    private static readonly Outlet s_empty = new([], static (_, _) => unit);
    internal Seq<Error> Errors { get; private init; }
    internal bool HasPreview { get; private init; }
    private Func<object?, Fin<object?>>? Project { get; init; }

    internal static Func<object?, Fin<object?>>? Projection(StateShape shape) => shape.Read(new Result(new Slot())).Project;

    private static Outlet Failed(Error error) => new([], (_, _) => error) { Errors = [error] };

    internal static Outlet Of(Delegate function, PolyType.Abstractions.IFunctionTypeShape signature, Option<Type> whole, bool expand) {
        MethodInfo? invoke = function.GetType().GetMethod(nameof(Action.Invoke));
        return signature.ReturnType.Type switch {
            _ when signature.IsVoidLike => s_empty,
            var type when expand && StateShape.Of(type) is StateShape.Record output => Members(new Slot().Within(type), output.Members),
            var type => StateShape.Of(type).Read(new Result(new Slot(),
                Optional(invoke?.ReturnParameter.GetCustomAttribute<TupleElementNamesAttribute>()
                    ?? (invoke?.ReturnType == function.Method.ReturnType ? function.Method.ReturnParameter.GetCustomAttribute<TupleElementNamesAttribute>() : null))
                    .Map(static held => toSeq(held.TransformNames)).IfNone([]), whole)),
        };
    }

    // --- [RESULTS]

    private sealed class Result(Slot slot, Seq<string?> names = default, Option<Type> whole = default) : IShapeReader<Outlet> {
        public Outlet Read<T>() where T : notnull
            => typeof(T) switch {
                var type when type == typeof(Unit) => s_empty,
                { IsConstructedGenericType: true } type when type.GetGenericTypeDefinition() is var kind
                    && (kind == typeof(IO<>) || kind == typeof(Fin<>) || kind == typeof(Reported<>) || kind == typeof(Previewed<>))
                    => StateShape.Of(type.GenericTypeArguments[0]).Read(new Wrapped(this, kind == typeof(Previewed<>))),
                var type when whole.IsSome => StateShape.Of<T>() is StateShape.Sequence sequence
                    ? Distributed(sequence.Element.Read(new Result(slot, names)), type)
                    : Failed(Fault.Of(RhinoReason.Mismatched, (whole, type))),
                { IsValueType: true, IsConstructedGenericType: true } when StateShape.Of<T>().Source is PolyType.Abstractions.IObjectTypeShape { IsTupleType: true } tuple
                    => Projected<ITuple>(toSeq(tuple.Properties).Map((property, index) =>
                        (StateShape.Of(property.PropertyType.Type).Read(new Result(slot.Under(tuple.Type, names.At(index).Bind(Optional).IfNone(property.Name)))),
                            new Func<ITuple, object?>(values => values[index]))).Strict(), value => Conversions.Cast<ITuple>(value, tuple.Type)),
                _ => Emitted<T>(),
            };

        private Outlet Emitted<T>() where T : notnull
            => Wire.For<T>(Side.Output).Match(
                Some: wire => Single<T>(slot, wire, Access.Item, static Fin<object?> (held) => held),
                None: () => slot.Holds(typeof(T)) ? Failed(slot.Repeated(typeof(T)))
                    : typeof(T).IsAssignableTo(typeof(Shapes)) ? Shaping<T>(slot, StateShape.Of<T>())
                    : Slot.Element(typeof(T)).Map(inner => inner.Read(new Carried(slot, typeof(T)))).IfNone(() => StateShape.Of<T>() switch {
                        StateShape.Sequence { Element: var element } => element.Read(new Listed(slot, typeof(T))),
                        StateShape.Mapping map => Pairs(slot, map),
                        StateShape.Record record => Members(slot.Within(typeof(T)), record.Members),
                        StateShape.Choice => Single<T>(slot, Slot.Selected<T>(), Access.Item, static Fin<object?> (held) => held),
                        StateShape.Cases cases => Cases(slot.Within(typeof(T)), cases),
                        StateShape.Value or StateShape.Maybe => Failed(slot.Missing(typeof(T))),
                    }));
    }

    private sealed class Wrapped(Result result, bool preview) : IShapeReader<Outlet> {
        public Outlet Read<T>() where T : notnull {
            Outlet inner = result.Read<T>();
            return inner with {
                HasPreview = preview || inner.HasPreview,
                Write = (at, value) => value switch {
                    Previewed<T> shown => inner.Write(at, shown.Value).Map(_ => at.Preview(shown.Draw)),
                    IO<T> effect => effect.RunSafe(at.Environment).Bind(held => inner.Write(at, held)),
                    Fin<T> outcome => outcome.Bind(held => inner.Write(at, held)),
                    Reported<T> reported => at.Notify(reported.Notices).RunSafe(at.Environment).Bind(_ => inner.Write(at, reported.Value)),
                    _ => Fault.Of(RhinoReason.Mismatched, (typeof(T), value?.GetType())),
                },
            };
        }
    }

    private static Outlet Distributed(Outlet item, Type type)
        => item with {
            Write = (at, value) =>
                from sequence in Conversions.Cast<IEnumerable>(value, type)
                let rows = toSeq(sequence.Cast<object?>()).Strict()
                from matched in Fault.Unless(rows.Count == at.Iterations.Count, RhinoReason.Mismatched, (type, at.Iterations.Count, rows.Count))
                from written in at.Iterations.Zip(rows).Traverse(row => item.Write(row.First, row.Second)
                    .MapFail(error => Fault.Of(RhinoReason.Failed, type, row.First.Index, error))).As()
                select unit,
        };

    // --- [VALUES]

    private sealed class Carried(Slot slot, Type carrier) : IShapeReader<Outlet> {
        public Outlet Read<T>() where T : notnull
            => Wire.For<T>(Side.Output).Map(wire => carrier switch {
                var type when type == typeof(Option<T>) => Single<T>(slot, wire, Access.Item, static held => Conversions.Cast<Option<T>>(held, typeof(T))
                    .Map(static option => option.Match(Some: static object? (value) => value, None: static () => null))),
                var type when type.GetGenericTypeDefinition() == typeof(Tagged<,>) => StateShape.Of(type.GenericTypeArguments[1]).Read(new Untagging<T>(slot, wire)),
                _ => Single<T>(slot, wire, Slot.AccessOf<T>(carrier), static Fin<object?> (value) => value),
            }).IfNone(() => Failed(slot.Missing(typeof(T))));
    }

    private sealed class Untagging<TItem>(Slot slot, Wire wire) : IShapeReader<Outlet> where TItem : notnull {
        public Outlet Read<T>() where T : notnull
            => Single<TItem>(slot, wire, Access.Item, static held => Conversions.Cast<Tagged<TItem, T>>(held, typeof(TItem))
                .Bind(static tagged => tagged.ToPear()).Map(static object? (pear) => pear));
    }

    private static Outlet Single<T>(Slot slot, Wire wire, Access access, Func<object?, Fin<object?>> shape) where T : notnull {
        Port<T> port = (slot with { Fallback = None }).Leaf<T>(access, Requirement.MayBeMissing, wire);
        return new([port], (at, value) => shape(value).Bind(held => at.Assigned(port, held))) { Project = shape };
    }

    // --- [COLLECTIONS]

    private sealed class Listed(Slot slot, Type carrier) : IShapeReader<Outlet> {
        public Outlet Read<T>() where T : notnull
            => Slot.Argument(typeof(T), typeof(Fin<>)).Map(failed => StateShape.Of(failed).Read(new Failures(slot)))
                .IfNone(() => Slot.Argument(typeof(T), typeof(Option<>)).Map(inner => StateShape.Of(inner).Read(new Items(slot, carrier, optional: true)))
                    .IfNone(() => new Items(slot, carrier).Read<T>()));
    }

    private sealed class Items(Slot slot, Type carrier, bool optional = false) : IShapeReader<Outlet> {
        public Outlet Read<T>() where T : notnull
            => Wire.For<T>(Side.Output).Match(
                Some: wire => Single<T>(slot, wire, Access.Twig, held => optional
                    ? Conversions.Cast<IEnumerable<Option<T>>>(held, carrier).Map(static object? (items) => items)
                    : Conversions.Cast<IEnumerable<T>>(held, carrier).Map(static object? (items) => items)),
                None: () => (optional, StateShape.Of<T>()) switch {
                    (false, StateShape.Sequence sequence) => sequence.Element.Read(new Branches(slot)),
                    (false, StateShape.Record record) => Rows(slot, record.Members),
                    (_, StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe)
                        => Failed(slot.Missing(optional ? carrier : typeof(T))),
                });
    }

    private sealed class Branches(Slot slot) : IShapeReader<Outlet> {
        public Outlet Read<T>() where T : notnull
            => Wire.For<T>(Side.Output).Map(wire => Single<T>(slot, wire, Access.Tree, static held => Conversions.Cast<IEnumerable>(held, typeof(T))
                .Map(static object? (rows) => Garden.TreeFromTwigs(rows.Cast<IEnumerable<T>>().Select(static row => Garden.TwigFromList(row))))))
                .IfNone(() => Failed(slot.Missing(typeof(T))));
    }

    private sealed class Column(Slot slot) : IShapeReader<Outlet> {
        public Outlet Read<T>() where T : notnull
            => Wire.For<T>(Side.Output).Map(wire => Single<T>(slot, wire, Access.Twig, static held => Conversions.Cast<Seq<Option<object>>>(held, typeof(T))
                .Bind(static cells => cells.Traverse(static cell => cell.Traverse(static value => Conversions.Cast<T>(value)).As()).As())
                .Map(static object? (items) => items))).IfNone(() => Failed(slot.Missing(typeof(T))));
    }

    private sealed class Failures(Slot slot) : IShapeReader<Outlet> {
        public Outlet Read<T>() where T : notnull
            => Wire.For<T>(Side.Output).Map(wire => {
                Port<T> port = slot.Leaf<T>(Access.Twig, Requirement.MayBeMissing, wire);
                return new Outlet([port], (at, value) =>
                    from source in Conversions.Cast<IEnumerable<Fin<T>>>(value, port.Key)
                    let results = toSeq(source).Strict()
                    from notified in at.Notify(results.Choose(static (index, result) => result.Match(
                        Succ: static _ => Option<SolveNotice>.None,
                        Fail: error => Some(SolveNotice.Warning(error.Message, index.ToString(CultureInfo.InvariantCulture)))))).RunSafe(at.Environment)
                    from written in at.Assigned(port, results.Map(static result => result.ToOption()).Strict())
                    select unit);
            }).IfNone(() => Failed(slot.Missing(typeof(T))));
    }

    // --- [PROJECTIONS]

    private static Outlet Projected<T>(Seq<(Outlet Part, Func<T, object?> Value)> parts, Func<object?, Fin<T>> read)
        => new(parts.Bind(static part => part.Part.Ports).Strict(), (at, value) => read(value)
            .Bind(source => parts.Traverse(part => part.Part.Write(at, part.Value(source))).As()).Map(static _ => unit)) {
            Errors = parts.Bind(static part => part.Part.Errors).Strict(),
            HasPreview = parts.Exists(static part => part.Part.HasPreview),
        };

    private static Outlet Rows(Slot slot, Seq<StateMember> members)
        => Projected<Seq<object>>(members.Map(member => (member.Shape.Read(new Column(slot.Under(member))),
            new Func<Seq<object>, object?>(rows => rows.Map(member.Held).Strict()))).Strict(),
            value => Conversions.Cast<IEnumerable>(value, slot.Key).Map(static rows => toSeq(rows.Cast<object>()).Strict()));

    private static Outlet Pairs(Slot slot, StateShape.Mapping map)
        => Projected<Seq<(object Key, object? Value)>>([
            (map.Index.Read(new Column(slot.Under(map.Type, nameof(KeyValuePair<,>.Key)))), static pairs => pairs.Map(static row => Some(row.Key)).Strict()),
            (map.Element.Read(new Column(slot.Under(map.Type, nameof(KeyValuePair<,>.Value)))), static pairs => pairs.Map(static row => Optional(row.Value)).Strict()),
        ], value => Conversions.Required(value, subject: slot.Key).Bind(map.Indexed.ToEntries).Map(static entries => entries.Strict()));

    private static Outlet Members(Slot slot, Seq<StateMember> members) {
        Outlet result = Projected<object>(members.Filter(member => !slot.Holds(member.Shape.Type))
            .Map(member => (member.Shape.Read(new Result(slot.Under(member))), new Func<object, object?>(record => member.Held(record).ValueUnsafe()))).Strict(),
            value => Optional(value).ToFin(Fault.Of(RhinoReason.Missing, slot.Key)));
        return result with { Ports = slot.Grouped(result.Ports) };
    }

    private static Outlet Cases(Slot slot, StateShape.Cases cases) {
        Name key = slot.Named(cases.Type);
        Alternatives alternatives = new(cases);
        bool union = cases.HasPayloads;
        Outlet chooser = union ? s_empty : Single<int>(slot with { Key = Some(key), Range = None }, alternatives.Chooser, Access.Item, static Fin<object?> (held) => held);
        Seq<Outlet> variants = cases.Variants.Map((variant, index) => !union && alternatives.Instance(index).IsSome
            ? s_empty : variant.Shape.Read(new Result(alternatives.Under(slot, index)))).Strict();
        Seq<Port> ports = variants.Map((variant, index) => Slot.Placed(variant.Ports, union
            ? new Placement.Optional(slot.Category(cases.Type)) { Hidden = false }
            : new Placement.Optional(cases.Variants[index].Name))).Bind(static row => row).Strict();
        return new(chooser.Ports + ports, (at, value) => Optional(value).Bind(cases.Unmarshal)
            .Bind(row => Conversions.Present(row.Index).Bind(at => variants.At(at)).Map(variant => (Variant: variant, row.Index, row.Payload)))
            .ToFin(Fault.Of(RhinoReason.Mismatched, (key, value?.GetType())))
            .Bind(row => chooser.Write(at, row.Index).Bind(_ => row.Variant.Write(at, row.Payload)))) {
            Errors = variants.Bind(static variant => variant.Errors).Strict(),
            HasPreview = variants.Exists(static variant => variant.HasPreview),
        };
    }

    private static Outlet Shaping<T>(Slot slot, StateShape shape) where T : notnull {
        Port<GeometryBase> port = slot.Under(typeof(Shapes), nameof(Shapes.Geometry)).Leaf<GeometryBase>(Access.Twig, Requirement.MayBeMissing, new Wire<GeometryBase>());
        Outlet named = Members(slot.Within(typeof(T)), shape switch {
            StateShape.Record { Source: PolyType.Abstractions.IObjectTypeShape source, Members: var members } when Slot.Argument(typeof(T), typeof(Batch<>)).IsNone
                => toSeq(source.Properties)
                    .Filter(static property => (property.MemberInfo switch {
                        PropertyInfo { GetMethod: { } getter } => getter.GetBaseDefinition().DeclaringType,
                        var member => member?.DeclaringType,
                    } ?? property.DeclaringType.Type) == typeof(T) && property.Name is not nameof(Shapes<>.Only))
                    .Choose(property => members.Find(member => member.Key == new Key.Named(property.Name))).Strict(),
            StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
        });
        return named with {
            Ports = port.Cons(named.Ports),
            Write = (at, value) =>
                from shapes in Conversions.Cast<Shapes>(value, slot.Named(typeof(T)))
                let warnings = shapes.Refusals.Map(static row => SolveNotice.Warning(row.Error.Message, row.Source.ToString(CultureInfo.InvariantCulture)))
                from notified in at.Notify(shapes.Findings.Map(static finding => SolveNotice.Remark(finding.ToString() ?? nameof(Finding))) + warnings).RunSafe(at.Environment)
                from geometry in at.Assigned(port, shapes.Geometry)
                from written in named.Write(at, shapes)
                select unit,
        };
    }
}
