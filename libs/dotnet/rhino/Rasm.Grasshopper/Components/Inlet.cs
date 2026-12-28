using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using System.Globalization;
using System.Runtime.CompilerServices;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.Types.Linguistic;
using GrasshopperIO;
using PolyType.Abstractions;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using SuperLinq;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Inlet(Seq<Port> Ports, Func<Solving, Fin<object?>> Read) {
    internal Seq<Guid> Pins { get; init; }
    internal Option<Type> Iteration { get; private init; }
    internal Seq<Error> Errors { get; init; }
    internal bool Timed { get; private init; }
    internal Func<object?, Fin<object?>>? Project { get; private init; }
    internal Func<Seq<object?>, object?> Joined { get; private init; } = static values => values[0];

    private static readonly Seq<Guid> s_tolerances = [AbsoluteTolerancePin.Id, RelativeTolerancePin.Id, AngularTolerancePin.Id];
    private static readonly HashMap<Type, Inlet> s_contexts = toHashMap(Seq<(Type, Inlet)>(
        (typeof(Solving), new([], static at => at)),
        (typeof(Conditions), new([], static at => at.Conditions.Map(static object? (held) => held)) { Pins = s_tolerances }),
        (typeof(Tolerances), new([], static at => at.Tolerance.Map(static object? (held) => held)) { Pins = s_tolerances }),
        (typeof(LengthUnit), new([], static at => at.Length.Map(static object? (held) => held)) { Pins = [UnitSystemPin.Id] }),
        (typeof(Language), new([], static at => at.Language) { Pins = [LinguisticCulturePin.Id] }),
        (typeof(CultureInfo), new([], static at => at.Language.Info()) { Pins = [LinguisticCulturePin.Id] }),
        (typeof(CancellationToken), new([], static at => at.Token)),
        (typeof(AnimationFrame), new([], static at => at.Animation.ToFin(Fault.Of(RhinoReason.Missing, typeof(AnimationFrame)))
            .Map(static object? (frame) => frame)) { Timed = true }),
        (typeof(Option<AnimationFrame>), new([], static at => at.Animation) { Timed = true }),
        (typeof(IProgress<double>), new([], static at => Fin.Succ<object?>(at.Progress))),
        (typeof(Option<IProgress<double>>), new([], static at => Some(at.Progress)))));

    internal static Inlet Failed(Error error) => new([], _ => error) { Errors = [error] };

    // --- [ARGUMENTS]

    internal static Inlet Of(Type type, Slot slot, bool expand)
        => expand && StateShape.Of(type) is StateShape.Record record
            ? record.Read(new Members(slot.Within(type), record.Stored))
            : s_contexts.Find(type).IfNone(() => type switch {
                var held when held == typeof(Indexing) => Indexed(slot),
                var held when held.IsAssignableTo(typeof(IPinned)) => StateShape.Of(held).Read(new Pinning()),
                _ => Slot.Argument(type, typeof(Seq<>)).Bind(static element => Slot.Argument(element, typeof(Iteration<>)))
                    .Map(whole => StateShape.Of(whole).Read(new Iterations(slot)))
                    .IfNone(() => Slot.Argument(type, typeof(Once<>)).Map(once => StateShape.Of(once).Read(new Shared(slot))).IfNone(() => Plain(type, slot))),
            });

    internal static Inlet Plain(Type type, Slot slot) => StateShape.Of(type).Read(new Input(slot));

    private sealed class Pinning : IShapeReader<Inlet> {
        public Inlet Read<T>() where T : notnull
            => StateShape.Of<T>().Built<T>(static _ => None).Bind(static value => Conversions.Cast<IPinned>(value))
                .Map(static pin => new Inlet([], at => pin.Read(at)) { Pins = [pin.Id] }).IfFail(Failed);
    }

    private static Inlet Indexed(Slot slot) {
        Port<int> port = slot.Leaf<int>(Access.Twig, Requirement.MustExist,
            new Wire<int> { Source = Some<Func<Port, Parameter<int>>>(static held => new IntegerParameter(held.Nomen, held.Access) { IsIndex = true }) });
        return new([port], at => {
            Port bound = at.Ports.Bound(Side.Input, port);
            return from index in at.Layout.Located(bound, Side.Input)
                   from held in bound.Read(at)
                   from twig in Conversions.Cast<Twig<int>>(held, bound.Key)
                   select (object?)new Indexing(toSeq(twig.NonNullItems).Strict(), at.Access.GetIndexing(index));
        });
    }

    private sealed class Iterations(Slot slot) : IShapeReader<Inlet> {
        public Inlet Read<T>() where T : notnull {
            Inlet inlet = new Input(slot).Read<T>();
            return inlet with {
                Iteration = Some(typeof(T)),
                Read = at => inlet.Read(at).Bind(static value => Conversions.Cast<T>(value, typeof(T))).Map(static object? (value) => value),
                Joined = static values => values.Map(static value => new Iteration<T>((T)value!)).Strict(),
            };
        }
    }

    private sealed class Shared(Slot slot) : IShapeReader<Inlet> {
        private readonly ConditionalWeakTable<FleetingCustomData, Lazy<Fin<object?>>> _values = [];

        public Inlet Read<T>() where T : notnull {
            Inlet inlet = new Input(slot).Read<T>();
            string key = $"{nameof(Once<>)}_{slot.Named(typeof(T))}";
            return inlet with {
                Ports = inlet.Ports.Map(static port => port with { Shared = true }).Strict(),
                Read = at => _values.GetOrAdd(at.Access.CustomData, data => new(() => data.Get(key, out Once<T> prior)
                    ? prior
                    : from value in inlet.Read(at)
                      from item in Conversions.Cast<T>(value, typeof(T))
                      let held = new Once<T>(item)
                      select fun(() => data.Set(key, held))().Return<object?>(held))).Value,
                Errors = inlet.Errors + inlet.Ports.Filter(static port => port.Access is not Access.Tree)
                    .Map(static port => (Error)Fault.Of(RhinoReason.Mismatched, (port.Key, port.Access))),
            };
        }
    }

    // --- [ITEMS]

    private sealed class Input(Slot slot) : IShapeReader<Inlet> {
        public Inlet Read<T>() where T : notnull
            => Wire.For<T>(Side.Input).Match(
                Some: wire => Item<T>(slot, wire),
                None: () => slot.Holds(typeof(T)) ? Failed(slot.Repeated(typeof(T)))
                    : Slot.Element(typeof(T)).Map(inner => inner.Read(new Carried(slot, typeof(T)))).IfNone(() => StateShape.Of<T>() switch {
                        StateShape.Sequence { Element: var element } => element.Read(new Collection<T>(slot)),
                        StateShape.Mapping map => Mapped(slot, map),
                        StateShape.Record record => new Members(slot.Within(typeof(T)), record.Stored).Read<T>(),
                        StateShape.Choice => Item<T>(slot, Slot.Selected<T>()),
                        StateShape.Cases cases => Cases(slot.Within(typeof(T)), cases),
                        StateShape.Value or StateShape.Maybe => Slot.Argument(typeof(T), typeof(Func<>))
                            .Map(options => StateShape.Of(options).Read(new OptionPorts(slot))).IfNone(() => Failed(slot.Missing(typeof(T)))),
                    }));
    }

    private static Inlet Item<T>(Slot slot, Wire wire) where T : notnull
        => Single<T>(slot, wire, Access.Item, Requirement.MustExist,
            static held => Conversions.Cast<Pear<T>>(held, typeof(T)).Map(static object? (pear) => pear.Item));

    private static Inlet Supplied(Slot slot, Inlet inlet, Option<object> absent = default)
        => slot.Vacant
            ? inlet with {
                Read = at => inlet.Ports.Map(port => at.Ports.Bound(Side.Input, port)).Strict() switch {
                    var ports => (ports.ForAll(static port => port.IsSettled) ? Fin.Succ(true)
                            : ports.Traverse(port => port.Arrives(at)).As().Map(static held => held.Exists(static arrived => arrived)))
                        .Bind(supplied => supplied ? inlet.Read(at) : Fin.Succ<object?>(absent.ValueUnsafe())),
                },
            }
            : inlet;

    private static Inlet Single<T>(Slot slot, Wire wire, Access access, Requirement requirement, Func<object?, Fin<object?>> shape) where T : notnull {
        Port<T> port = slot.Leaf<T>(access, requirement, wire);
        return new([port], at => at.Ports.Bound(Side.Input, port).Read(at).Bind(shape)) { Project = shape };
    }

    private sealed class Carried(Slot slot, Type carrier) : IShapeReader<Inlet> {
        public Inlet Read<T>() where T : notnull
            => Wire.For<T>(Side.Input).Map(wire => carrier switch {
                var type when type == typeof(Option<T>) => Single<T>(slot, wire, Access.Item, Requirement.MayBeMissing,
                    static Fin<object?> (held) => Optional(held as Pear<T>).Map(static pear => pear.Item)),
                var type when type.GetGenericTypeDefinition() == typeof(Tagged<,>) => StateShape.Of(type.GenericTypeArguments[1]).Read(new Tagging<T>(slot, wire)),
                _ => Single<T>(slot, wire, Slot.AccessOf<T>(carrier), carrier == typeof(Pear<T>) ? Requirement.MustExist : Requirement.MayBeMissing, static Fin<object?> (value) => value),
            }).IfNone(() => Failed(slot.Missing(typeof(T))));
    }

    private sealed class Tagging<TItem>(Slot slot, Wire wire) : IShapeReader<Inlet> where TItem : notnull {
        public Inlet Read<T>() where T : notnull
            => Single<TItem>(slot, wire, Access.Item, Requirement.MustExist, static held => Conversions.Cast<Pear<TItem>>(held, typeof(TItem))
                .Bind(static pear => Tagged.Of<TItem, T>(pear)).Map(static object? (tagged) => tagged));
    }

    // --- [COLLECTIONS]

    private sealed class Collection<TCollection>(Slot slot, bool optional = false) : IShapeReader<Inlet> where TCollection : notnull {
        public Inlet Read<T>() where T : notnull
            => Wire.For<T>(Side.Input).Match(
                Some: wire => optional
                    ? Items<T, Option<T>>(wire, static twig => toSeq(twig.Pears).Map(static pear => Optional(pear).Map(static item => item.Item)).Strict())
                    : Items<T, T>(wire, static twig => toSeq(twig.NonNullItems).Strict()),
                None: () => (optional, StateShape.Of<T>()) switch {
                    (false, StateShape.Sequence { Element: var inner }) => inner.Read(new Branches(slot, typeof(TCollection), column: false)),
                    (false, StateShape.Maybe { Inner: var inner }) when Slot.Argument(typeof(T), typeof(Option<>)).IsSome => inner.Read(new Collection<TCollection>(slot, optional: true)),
                    (false, StateShape.Record record) when typeof(TCollection) == typeof(Seq<T>) => Rows<T>(slot, record.Stored),
                    (_, StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe)
                        => Failed(slot.Missing(typeof(TCollection))),
                });

        private Inlet Items<T, TItem>(Wire wire, Func<Twig<T>, Seq<TItem>> items) where T : notnull where TItem : notnull
            => (typeof(TCollection) == typeof(Seq<TItem>)
                    ? Some<Func<Seq<TItem>, object>>(static values => values)
                    : StateShape.Collection<TCollection, TItem>().Bind(static form => form.Made)
                        .Map(static make => new Func<Seq<TItem>, object>(values => make(values))))
                .Map(make => Single<T>(slot, wire, Access.Twig, Requirement.MayBeMissing, held => Conversions.Cast<Twig<T>>(held, slot.Key)
                    .Map(object? (twig) => make(items(twig)))))
                .IfNone(() => Failed(slot.Missing(typeof(TCollection))));
    }

    private sealed class Column(Slot slot) : IShapeReader<Inlet> {
        public Inlet Read<T>() where T : notnull
            => Wire.For<T>(Side.Input).Match(
                Some: wire => Single<T>(slot, wire, Access.Twig, Requirement.MayBeMissing, static held => Conversions.Cast<Twig<T>>(held, typeof(T))
                    .Map(static object? (twig) => toSeq(twig.Pears).Map(static object? (pear) => pear is null ? null : pear.Item).Strict())),
                None: () => StateShape.Of<T>() is StateShape.Sequence sequence
                    ? sequence.Element.Read(new Branches(slot, typeof(T), column: true)) : Failed(slot.Missing(typeof(T))));
    }

    private sealed class Branches(Slot slot, Type carrier, bool column) : IShapeReader<Inlet> {
        public Inlet Read<T>() where T : notnull
            => Wire.For<T>(Side.Input).Filter(_ => carrier == (column ? typeof(Seq<T>) : typeof(Seq<Seq<T>>)))
                .Map(wire => Single<T>(slot, wire, Access.Tree, Requirement.MayBeMissing, held => Conversions.Cast<Tree<T>>(held, typeof(T))
                    .Map(static tree => toSeq(tree.AllTwigs).Map(static twig => toSeq(twig.NonNullItems).Strict()).Strict())
                    .Map(object? (rows) => column ? rows.Map(static object? (row) => row).Strict() : rows)))
                .IfNone(() => Failed(slot.Missing(carrier)));
    }

    private static Inlet Mapped(Slot slot, StateShape.Mapping map)
        => Zipped(slot,
            [map.Index.Read(new Column(slot.Under(map.Type, nameof(KeyValuePair<,>.Key)))),
             map.Element.Read(new Column(slot.Under(map.Type, nameof(KeyValuePair<,>.Value))))],
            cells => (Conversions.Required(cells[0], subject: map.Index.Type), Conversions.Required(cells[1], subject: map.Element.Type))
                .Apply(static (object Key, object? Value) (key, value) => (key, value)).As(),
            rows => map.FromEntries(rows).Map(static object? (value) => value));

    private static Inlet Zipped<TRow>(Slot slot, Seq<Inlet> columns, Func<Seq<object?>, Fin<TRow>> row, Func<Seq<TRow>, Fin<object?>> whole)
        => new(columns.Bind(static column => column.Ports).Strict(), at =>
            from read in columns.Traverse(column => column.Read(at).Bind(held => Conversions.Cast<Seq<object?>>(held, slot.Named(typeof(TRow))))).As()
            let counts = read.Map(static cells => cells.Count).Strict()
            from matched in Fault.Unless(counts.Distinct().Count <= 1, RhinoReason.Mismatched, (slot.Named(typeof(TRow)), counts))
            from rows in toSeq(read.Map(static IEnumerable<object?> (cells) => cells).Transpose()).Traverse(cells => row(toSeq(cells).Strict())).As()
            from made in whole(rows)
            select made) { Errors = columns.Bind(static column => column.Errors).Strict() };

    // --- [RECORDS]

    private static Func<Seq<object?>, Fin<T>> Builder<T>(Seq<StateMember> members) where T : notnull {
        HashMap<Key, int> indices = toHashMap(members.Map(static (member, index) => (member.Key, index)));
        StateShape shape = StateShape.Of<T>();
        return cells => shape.Built<T>(member => indices.Find(member.Key).Bind(index => Optional(cells[index])));
    }

    private static Inlet Rows<T>(Slot slot, Seq<StateMember> members) where T : notnull
        => Zipped(slot, members.Map(member => member.Shape.Read(new Column(slot.Under(member)))).Strict(), Builder<T>(members), static rows => rows);

    private sealed class Members(Slot slot, Seq<StateMember> members) : IShapeReader<Inlet> {
        public Inlet Read<T>() where T : notnull {
            Func<Seq<object?>, Fin<T>> build = Builder<T>(members);
            HashMap<Key, (double Low, double High)> bounds = Ranges<T>.Bounds(slot.Fallback);
            Seq<Inlet> parts = members.Map(member => slot.Under(member, bounds.Find(member.Key)) switch {
                var under => Supplied(under, member.Shape.Read(new Input(under)), slot.Fallback.Bind(member.Held)),
            }).Strict();
            return new(slot.Grouped(parts.Bind(static part => part.Ports).Strict()), at => parts.Traverse(part => part.Read(at)).As()
                    .Bind(build).Bind(made => Ranges<T>.Rules.FoldM(made, (held, rule) => rule(at.Access, held)).As())
                    .Map(static object? (made) => made)) { Errors = parts.Bind(static part => part.Errors).Strict() };
        }
    }

    private sealed class Ranged<TState>(Property<TState> leaf) : IShapeReader<Option<Func<IDataAccess, TState, Fin<TState>>>> where TState : notnull {
        public Option<Func<IDataAccess, TState, Fin<TState>>> Read<T>() where T : notnull
            => from typed in Optional(leaf as Property<TState, T>)
               from write in typed.Write
               select new Func<IDataAccess, TState, Fin<TState>>((access, state) =>
                   (from value in typed.Read(state)
                    from domain in Optional(typed.Domain(state) as Domain<T>.Measured)
                    let nearest = domain.Nearest(value)
                    from error in nearest.Refusal
                    select write(state, nearest.At).Map(next => {
                        access.AddWarning($"{typed.Name} lies outside its range", error.Message);
                        return next;
                    })).IfNone(state));
    }

    private static class Ranges<T> where T : notnull {
        internal static Seq<Func<IDataAccess, T, Fin<T>>> Rules { get; } = Property.Derived<T>().Choose(static leaf => leaf.Open(new Ranged<T>(leaf))).Strict();

        internal static HashMap<Key, (double Low, double High)> Bounds(Option<object> fallback)
            => (fallback.Bind(static held => held is T typed ? Some(typed) : None) || StateShape.Of<T>().Built<T>(static _ => None).ToOption())
                .Map(static seed => toHashMap(Property.Derived<T>().Choose(leaf =>
                    from scale in leaf.Measure(seed)
                    let range = scale.Usual.IfNone((scale.Signed ? -scale.High.At : scale.Low.At, scale.High.At))
                    where double.IsFinite(range.Low) && double.IsFinite(range.High) && range.High > range.Low
                    select (leaf.Key, range)).DistinctBy(static row => row.Key))).IfNone([]);
    }

    // --- [ALTERNATIVES]

    private static Inlet Cases(Slot slot, StateShape.Cases cases) {
        Name key = slot.Named(cases.Type);
        Alternatives alternatives = new(cases);
        return cases.HasPayloads ? Union(slot, cases, key, alternatives) : Selected(slot, cases, key, alternatives);
    }

    private static Inlet Selected(Slot slot, StateShape.Cases cases, Name key, Alternatives alternatives) {
        Option<(int Index, object Payload)> preferred = slot.Fallback.Bind(cases.Unmarshal);
        int selected = preferred.Map(static row => row.Index).IfNone(0);
        Inlet Variant(int index, bool separate) => alternatives.Instance(index).Match(
            Some: instance => new Inlet([], _ => instance),
            None: () => cases.Variants[index].Shape.Read(new Input((separate ? alternatives.Under(slot, index) : slot) with {
                Fallback = preferred.Filter(held => held.Index == index).Map(static held => held.Payload),
            })));
        Seq<Inlet> shared = cases.Variants.Map((variant, index) => Variant(index, variant.Shape is not StateShape.Record)).Strict();
        bool clashes = shared.Bind(static inlet => inlet.Ports).GroupBy(static port => port.Key)
            .Any(static group => group.DistinctBy(static port => port with { MemberPaths = [] }).Skip(1).Any());
        Seq<Inlet> variants = clashes ? cases.Variants.Map((_, index) => Variant(index, separate: true)).Strict() : shared;
        Inlet chooser = Supplied(slot, Item<int>(slot with { Key = Some(key), Fallback = Some<object>(selected), Range = None }, alternatives.Chooser));
        Seq<Port> ports = toSeq(variants.SelectMany((inlet, index) => inlet.Ports.Select(port => (Port: port, Index: index)))
            .GroupBy(static row => row.Port.Key).Select(group => {
                Port offered = group.FirstOrDefault(row => row.Index == selected).Port ?? group.First().Port;
                Placement.Optional placement = offered.Placement as Placement.Optional ?? new Placement.Optional(slot.Category(cases.Type));
                return offered with {
                    MemberPaths = toSeq(group.SelectMany(static row => row.Port.MemberPaths)).Distinct().Strict(),
                    Cases = toSeq(group.SelectMany(row => row.Port.Cases.IsEmpty
                        ? Seq(Seq((key, row.Index))) : row.Port.Cases.Map(branch => branch.Add((key, row.Index))))).Distinct().Strict(),
                    CaseVisibility = group.Any(static row => row.Port.CaseVisibility || row.Port.Placement is not Placement.Optional { Hidden: true }),
                    Placement = placement with { Hidden = !group.Any(row => row.Index == selected && row.Port.Placement is not Placement.Optional { Hidden: true }) },
                    Requirement = Requirement.MayBeMissing,
                };
            })).Strict();
        return new(chooser.Ports + ports, at =>
            from value in chooser.Read(at)
            from index in Conversions.Cast<int>(value ?? selected, key)
            from variant in Conversions.Present(index).Bind(at => variants.At(at)).ToFin(Fault.Of(RhinoReason.OutOfRange, (key, index)))
            from payload in variant.Read(at)
            from made in Optional(payload).Bind(held => cases.Marshal(index, held)).ToFin(Fault.Of(RhinoReason.Mismatched, (key, index)))
            select (object?)made) { Errors = variants.Bind(static variant => variant.Errors).Strict() };
    }

    private static Inlet Union(Slot slot, StateShape.Cases cases, Name key, Alternatives alternatives) {
        Option<(int Index, object Payload)> preferred = slot.Fallback.Bind(cases.Unmarshal);
        Seq<Inlet> payloads = cases.Variants.Map((variant, index) => (alternatives.Under(slot, index) with {
            Vacant = true,
            Fallback = preferred.Filter(held => held.Index == index).Map(static held => held.Payload),
        }) switch {
            var under => variant.Shape.Read(new Input(under)) switch {
                { Ports.IsEmpty: true, Errors.IsEmpty: true } => Failed(under.Missing(variant.Shape.Type)),
                var inlet => Supplied(under, inlet),
            },
        }).Strict();
        Seq<Port> ports = payloads.Bind(static payload => payload.Ports).Strict();
        bool wired = ports.Exists(static port => port.Placement is Placement.Wired);
        string category = slot.Category(cases.Type);
        return new(ports.Map(port => port with {
            Placement = port.Placement is Placement.Optional spread
                ? spread with { Category = $"{category}: {spread.Category}", Hidden = wired || spread.Hidden }
                : new Placement.Optional(category) { Hidden = false },
        }).Strict(),
            at => payloads.Traverse(payload => payload.Read(at)).As()
                .Bind(Fin<object?> (values) => values.Choose((index, value) => Optional(value).Map(held => (Index: index, Payload: held))) switch {
                    [var single] => cases.Marshal(single.Index, single.Payload)
                        .ToFin(Fault.Of(RhinoReason.Mismatched, (key, single.Payload.GetType()))).Map(static object? (made) => made),
                    [] => slot.Fallback.ToFin(Fault.Of(RhinoReason.Missing, key)).Map(static object? (held) => held),
                    var many => Fault.Of(RhinoReason.Repeated, (key, many.Map(static row => row.Index))),
                })) { Errors = payloads.Bind(static payload => payload.Errors).Strict() };
    }
}

internal sealed class OptionPorts(Slot slot) : IShapeReader<Inlet> {
    private delegate void Apply<TBuffer>(ref TBuffer buffer);

    private sealed record OptionPort<TBuffer>(Inlet Inlet, Func<object, Fin<Apply<TBuffer>>> Assign);

    public Inlet Read<T>() where T : notnull
        => !slot.Holds(typeof(T)) && StateShape.Of<T>().Source is IObjectTypeShape<T> { Constructor.IsPublic: true } shape
            && shape.Constructor.Accept(new OptionsConstructor<T>(slot.Within(typeof(T)), shape)) is Inlet inlet
            ? inlet
            : Inlet.Failed(slot.Missing(typeof(T)));

    private sealed class OptionsConstructor<T>(Slot slot, IObjectTypeShape<T> shape) : TypeShapeVisitor where T : notnull {
        public override object? VisitConstructor<TDeclaringType, TArgumentState>(IConstructorShape<TDeclaringType, TArgumentState> constructorShape, object? state = null)
            => constructorShape switch {
                IConstructorShape<T, TArgumentState> { Parameters.Count: 0 } simple => Listed(simple.GetDefaultConstructor(), static (ref value) => value),
                IConstructorShape<T, TArgumentState> initialized when initialized.Parameters.All(static parameter =>
                    parameter.Kind is ParameterKind.MemberInitializer || !parameter.IsRequired || parameter.HasDefaultValue)
                    => Listed(initialized.GetArgumentStateConstructor(), initialized.GetParameterizedConstructor().Invoke, initialized.Parameters, static buffer => buffer.Return()),
                _ => null,
            };

        private Inlet Listed<TBuffer>(Func<TBuffer> start, Getter<TBuffer, T> finish, IReadOnlyList<IParameterShape>? arguments = null, Action<TBuffer>? release = null) {
            T Make(Seq<Apply<TBuffer>> initialize) {
                TBuffer buffer = start();
                try {
                    foreach (Apply<TBuffer> apply in initialize)
                        apply(ref buffer);
                    return finish(ref buffer);
                } finally {
                    release?.Invoke(buffer);
                }
            }

            OptionProperty<T, TBuffer> read = new(slot, Make([]), arguments);
            Seq<OptionPort<TBuffer>> offered = toSeq(shape.Properties).Choose(property => Optional(property.Accept(read) as OptionPort<TBuffer>)).Strict();
            return new Inlet(Slot.Placed(offered.Bind(static option => option.Inlet.Ports), new Placement.Optional(slot.Category(typeof(T)))),
                at => offered.Traverse(option => option.Inlet.Read(at).Bind(value => Optional(value).Traverse(option.Assign).As())).As()
                    .Map(object? (options) => {
                        Seq<Apply<TBuffer>> initialize = options.Somes().Strict();
                        return new Func<T>(() => Make(initialize));
                    })) {
                Errors = offered.Bind(static option => option.Inlet.Errors).Strict(),
            };
        }
    }

    private sealed class OptionProperty<T, TBuffer>(Slot slot, T sample, IReadOnlyList<IParameterShape>? arguments) : TypeShapeVisitor where T : notnull {
        public override object? VisitProperty<TDeclaringType, TPropertyType>(IPropertyShape<TDeclaringType, TPropertyType> propertyShape, object? state = null)
            => propertyShape is { IsField: false, HasGetter: true, IsGetterPublic: true } && sample is TDeclaringType example
                ? (arguments is null
                        ? propertyShape is IPropertyShape<TBuffer, TPropertyType> { HasSetter: true, IsSetterPublic: true } property
                            ? Optional(property.GetSetter())
                            : None
                        : Optional(arguments.OfType<IParameterShape<TBuffer, TPropertyType>>().FirstOrDefault(parameter => parameter.IsPublic
                            && ((parameter.MemberInfo is { } member && member == propertyShape.MemberInfo)
                                || string.Equals(parameter.Name, propertyShape.Name, StringComparison.OrdinalIgnoreCase))))
                            .Map(static parameter => parameter.GetSetter()))
                    .Map(assign => {
                        Slot field = slot.Under(typeof(T), propertyShape.Name) with {
                            Fallback = Optional<object>(propertyShape.GetGetter()(ref example)),
                            Range = Slot.RangeOf(propertyShape.AttributeProvider.GetCustomAttribute<RangeAttribute>(inherit: true)),
                        };
                        return (object)new OptionPort<TBuffer>(Inlet.Plain(propertyShape.PropertyType.Type, field),
                            value => value is TPropertyType typed
                                ? Fin.Succ<Apply<TBuffer>>((ref buffer) => assign(ref buffer, typed))
                                : Fault.Of(RhinoReason.Mismatched, (field, value.GetType())));
                    })
                    .ValueUnsafe()
                : null;
    }
}
