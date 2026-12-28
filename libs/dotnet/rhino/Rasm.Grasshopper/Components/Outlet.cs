using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Parameters;
using GrasshopperIO;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Outlet(Seq<Port> Ports, Func<EnvIO, object?, Fin<IterationResult>> Solved) {
    private static readonly Outlet s_empty = new([], static (_, _) => new IterationResult(static _ => unit));
    internal Seq<Error> Errors { get; private init; }
    internal bool HasPreview { get; private init; }
    internal bool Refines { get; private init; }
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
                    && (kind == typeof(IO<>) || kind == typeof(Fin<>) || kind == typeof(Reported<>) || kind == typeof(Previewed<>) || kind == typeof(Refined<>))
                    => StateShape.Of(type.GenericTypeArguments[0]).Read(new Wrapped(this, kind)),
                var type when whole.IsSome => StateShape.Of<T>() is StateShape.Sequence sequence
                    ? Distributed(sequence.Element.Read(new Result(slot, names)), type)
                    : Failed(Fault.Of(RhinoReason.Mismatched, (whole, type))),
                { IsValueType: true, IsConstructedGenericType: true } when StateShape.Of<T>().Source is PolyType.Abstractions.IObjectTypeShape { IsTupleType: true } tuple
                    => Projected(toSeq(tuple.Properties).Map((property, index) =>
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

    private sealed class Wrapped(Result result, Type wrapper) : IShapeReader<Outlet> {
        public Outlet Read<T>() where T : notnull {
            Outlet inner = result.Read<T>();
            return inner with {
                HasPreview = wrapper == typeof(Previewed<>) || inner.HasPreview,
                Refines = wrapper == typeof(Refined<>) || inner.Refines,
                Solved = (environment, value) => value switch {
                    Previewed<T> shown => inner.Solved(environment, shown.Value)
                        .Map(solved => solved.With(at => at.Shown(shown.Preview, inner.Ports.Head, Optional((shown.Value as IPear)?.Meta)))),
                    Refined<T> refined => IterationResult.Refining(refined.Coarse, refined.Finer, inner.Solved).RunSafe(environment),
                    IO<T> effect => effect.RunSafe(environment).Bind(held => inner.Solved(environment, held)),
                    Fin<T> outcome => outcome.Bind(held => inner.Solved(environment, held)),
                    Reported<T> reported => IterationResult.Reported(inner.Solved(environment, reported.Value), reported.Notices),
                    _ => Fault.Of(RhinoReason.Mismatched, (typeof(T), value?.GetType())),
                },
            };
        }
    }

    private static Outlet Distributed(Outlet item, Type type)
        => item with {
            Solved = (_, value) => Conversions.Cast<IEnumerable>(value, type).Map(sequence => toSeq(sequence.Cast<object?>()).Strict())
                .Map(rows => new IterationResult(at =>
                    from matched in Fault.Unless(rows.Count == at.Iterations.Count, RhinoReason.Mismatched, (type, at.Iterations.Count, rows.Count))
                    from written in at.Iterations.Zip(rows).Traverse(row => item.Solved(row.First.Environment, row.Second).Bind(result => result.Write(row.First))
                        .MapFail(error => Fault.Of(RhinoReason.Failed, type, row.First.Index, error))).As()
                    select unit)),
        };

    // --- [ITEMS]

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
        return new([port], (_, value) => shape(value).Map(held => new IterationResult(at => at.Assigned(port, held)))) { Project = shape };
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
                .Map(static object? (items) => items))).IfNone(() => StateShape.Of<T>() is StateShape.Sequence sequence
                    ? Celled(sequence.Element.Read(new Branches(slot)), typeof(T))
                    : Failed(slot.Missing(typeof(T))));
    }

    private static Outlet Celled(Outlet branches, Type type)
        => branches with { Solved = (environment, value) => Conversions.Cast<Seq<Option<object>>>(value, type).Bind(cells => branches.Solved(environment, cells.Somes().Strict())) };

    private sealed class Failures(Slot slot) : IShapeReader<Outlet> {
        public Outlet Read<T>() where T : notnull
            => Wire.For<T>(Side.Output).Map(wire => {
                Port<T> port = slot.Leaf<T>(Access.Twig, Requirement.MayBeMissing, wire);
                return new Outlet([port], (_, value) =>
                    from source in Conversions.Cast<IEnumerable<Fin<T>>>(value, port.Key)
                    let results = toSeq(source).Strict()
                    let items = results.Map(static result => result.ToOption()).Strict()
                    let notices = results.Choose(static (index, result) => result.Match(
                        Succ: static _ => Option<SolveNotice>.None,
                        Fail: error => Some(SolveNotice.Warning(error.Message, index.ToString(CultureInfo.InvariantCulture))))).Strict()
                    select new IterationResult(at => at.Notify(notices).RunSafe(at.Environment).Bind(_ => at.Assigned(port, items))));
            }).IfNone(() => Failed(slot.Missing(typeof(T))));
    }

    // --- [PROJECTIONS]

    private static Outlet Projected<T>(Seq<(Outlet Part, Func<T, object?> Value)> parts, Func<object?, Fin<T>> read)
        => new(parts.Bind(static part => part.Part.Ports).Strict(), (environment, value) => read(value)
            .Bind(source => parts.Traverse(part => part.Part.Solved(environment, part.Value(source))).As()).Map(IterationResult.Of)) {
            Errors = parts.Bind(static part => part.Part.Errors).Strict(),
            HasPreview = parts.Exists(static part => part.Part.HasPreview),
            Refines = parts.Exists(static part => part.Part.Refines),
        };

    private static Outlet Rows(Slot slot, Seq<StateMember> members)
        => Projected(members.Map(member => (member.Shape.Read(new Column(slot.Under(member))),
            new Func<Seq<object>, object?>(rows => rows.Map(member.Held).Strict()))).Strict(),
            value => Conversions.Cast<IEnumerable>(value, slot.Key).Map(static rows => toSeq(rows.Cast<object>()).Strict()));

    private static Outlet Pairs(Slot slot, StateShape.Mapping map)
        => Projected([
            (map.Index.Read(new Column(slot.Under(map.Type, nameof(KeyValuePair<,>.Key)))), static pairs => pairs.Map(static row => Some(row.Key)).Strict()),
            (map.Element.Read(new Column(slot.Under(map.Type, nameof(KeyValuePair<,>.Value)))), static pairs => pairs.Map(static row => Optional(row.Value)).Strict()),
        ], value => Conversions.Required(value, subject: slot.Key).Bind(map.Indexed.ToEntries).Map(static entries => entries.Strict()));

    private static Outlet Members(Slot slot, Seq<StateMember> members) {
        Outlet result = Projected(members.Filter(member => !slot.Holds(member.Shape.Type))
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
        return new(chooser.Ports + ports, (environment, value) => Optional(value).Bind(cases.Unmarshal)
            .Bind(row => Conversions.Present(row.Index).Bind(at => variants.At(at)).Map(variant => (Variant: variant, row.Index, row.Payload)))
            .ToFin(Fault.Of(RhinoReason.Mismatched, (key, value?.GetType())))
            .Bind(row => chooser.Solved(environment, row.Index)
                .Bind(chosen => row.Variant.Solved(environment, row.Payload).Map(result => result.With(chosen.Write))))) {
            Errors = variants.Bind(static variant => variant.Errors).Strict(),
            HasPreview = variants.Exists(static variant => variant.HasPreview),
            Refines = variants.Exists(static variant => variant.Refines),
        };
    }

    private static Outlet Shaping<T>(Slot slot, StateShape shape) where T : notnull {
        Seq<StateMember> members = shape is StateShape.Record record ? record.Members : [];
        Outlet whole = Slot.Argument(typeof(T), typeof(Partial<>)).Bind(_ => members.Find(static member => member.Key == new Key.Named(nameof(Partial<>.Made)))).Match(
            Some: made => {
                Outlet inner = made.Shape.Read(new Result(slot));
                return inner with { Solved = (environment, value) => inner.Solved(environment, Optional(value).Bind(made.Held).ValueUnsafe()) };
            },
            None: () => Shaped(typeof(T).IsAssignableTo(typeof(PartialShapes)) ? [] : members));
        return whole with {
            Solved = (environment, value) => IterationResult.Reported(whole.Solved(environment, value), value is PartialShapes partial
                ? partial.Refusals.Map(static row => SolveNotice.Warning(row.Error.Message, string.Join(';', row.At.Map(static at => at.ToString(CultureInfo.InvariantCulture))))).Strict()
                : []),
        };

        Outlet Shaped(Seq<StateMember> declared) {
            Port<GeometryBase> port = slot.Under(typeof(Shapes), nameof(Shapes.Geometry)).Leaf<GeometryBase>(Access.Twig, Requirement.MayBeMissing, new Wire<GeometryBase>());
            Outlet named = Members(slot.Within(typeof(T)), shape is StateShape.Record { Source: PolyType.Abstractions.IObjectTypeShape source }
                ? toSeq(source.Properties)
                    .Filter(static property => (property.MemberInfo switch {
                        PropertyInfo { GetMethod: { } getter } => getter.GetBaseDefinition().DeclaringType,
                        var member => member?.DeclaringType,
                    } ?? property.DeclaringType.Type) == typeof(T) && property.Name is not nameof(Shapes<>.Only))
                    .Choose(property => declared.Find(member => member.Key == new Key.Named(property.Name))).Strict()
                : []);
            return named with {
                Ports = port.Cons(named.Ports),
                Solved = (environment, value) =>
                    from shapes in Conversions.Cast<Shapes>(value, slot.Named(typeof(T)))
                    from result in IterationResult.Reported(named.Solved(environment, shapes),
                        shapes.Findings.Map(static finding => SolveNotice.Remark(finding.ToString() ?? nameof(Finding))).Strict())
                    select result.With(at => at.Assigned(port, shapes.Geometry)),
            };
        }
    }
}
