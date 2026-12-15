using System.Collections.Generic;
using System.Globalization;
using Eto.Forms;
using Grasshopper2;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Parameters;
using Grasshopper2.Types;
using Grasshopper2.Types.Assistant;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.Slider;
using Grasshopper2.Undo;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing.Properties;
using Rhino;
using Rhino.DocObjects;
using Thinktecture.Internal;

namespace Rasm.Grasshopper.Types;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Metric { Length = 0, Area = 1, Volume = 2 }

// --- [MODELS] --------------------------------------------------------------------------

public abstract record TypeDefinition(Guid Id) {
    private protected static readonly AtomHashMap<Type, (TypeDefinition Definition, Type Host)> s_entries = AtomHashMap<Type, (TypeDefinition Definition, Type Host)>();

    internal abstract Type Item { get; }

    internal abstract IO<Type> Registered(Type marker);

    internal Fin<AbstractParameter> Constructed(Nomen nomen, Access access)
        => from entry in s_entries.Find(Item).ToFin(Fault.Of(RhinoReason.Missing, Item))
           from made in Try.lift(() => Activator.CreateInstance(entry.Host, nomen, access)).Run()
           from parameter in Conversions.Cast<AbstractParameter>(made, entry.Host)
           select parameter;

    internal static Option<TypeDefinition> Declared(Type item) => s_entries.Find(item).Map(static entry => entry.Definition);
}

public sealed record TypeDefinition<T>(Guid Id) : TypeDefinition(Id) where T : notnull {
    public Option<(string Singular, string Plural, string Article)> Name { get; init; }
    public Option<IIcon> Icon { get; init; } = DerivedDefaults<T>.Icon;
    public Func<Pear<T>, (string Primary, string Secondary)> Description { get; init; } = DerivedDefaults<T>.Described;
    public Option<Func<Pear<T>, IValueDisplay>> Display { get; init; }
    public Func<T, Option<string>> Invalid { get; init; } = static _ => None;
    public Option<TextForm<T>> Text { get; init; } = TextForm<T>.Derived;
    public StoredForm<T> Storage { get; init; } = ShapeArchive.Stored<T>();
    public Option<Func<T, T>> Copy { get; init; }
    public Option<Func<T, T, int>> Sort { get; init; } = DerivedDefaults<T>.Sort;
    public Option<GeometryRole<T>> Geometry { get; init; }
    public Option<Func<T, Curve>> Curve { get; init; }
    public Option<Func<T, Brep>> Surface { get; init; }
    public Option<Func<Pear<T>, RhinoDoc, Fin<Option<IPear>>>> Link { get; init; }
    public Option<Func<Pear<T>, IO<Option<Pear<T>>>>> Pick { get; init; }
    public Seq<Conversion> Conversions { get; init; }
    public Seq<Preset<T>> Presets { get; init; } = DerivedDefaults<T>.Presets;
    public Option<Func<Parameter<T>, Control>> Control { get; init; } = DerivedDefaults<T>.Control;
    public Option<Type> Arithmetic { get; init; }
    public Func<ParameterDefinition<T>, ParameterDefinition<T>> Parameter { get; init; } = static parameter => parameter;

    internal override Type Item => typeof(T);

    internal override IO<Type> Registered(Type marker)
        => from keyed in IO.lift(Fault.Unless(DerivedDefaults<T>.Keyed.IsNone || DerivedDefaults<T>.KeyAssistant.IsSome, RhinoReason.Missing, marker))
           from named in IO.lift(Name.Match(
               Some: static name => fun(() => Naming.AddName(typeof(T), name.Singular, name.Plural, name.Article)),
               None: static () => fun(() => Naming.AddName(typeof(T)))))
           from assisted in IO.lift(() => Fault.Unless(TypeAssistantServer.Register(new DeclaredAssistant<T>(this)), RhinoReason.Declined, marker))
           from curved in Curve.Traverse(curve => IO.lift(() => Fault.Unless(TypeAssistantServer.Register(new DeclaredCurveAssistant<T>(curve)), RhinoReason.Declined, marker))).As()
           from surfaced in Surface.Traverse(surface => IO.lift(() => Fault.Unless(TypeAssistantServer.Register(new DeclaredSurfaceAssistant<T>(surface)), RhinoReason.Declined, marker))).As()
           from converted in (DerivedConversions.Of<T>() + Conversions).Traverse(static conversion => conversion.Registered).As()
               .MapFail(inner => Fault.Of(RhinoReason.Declined, marker, inner: inner))
           from arithmetic in Arithmetic.Traverse(repository => IO.lift(() => Fault.Unless(repository.IsAssignableTo(typeof(ArithmeticRepository)), RhinoReason.Mismatched, repository)
               .Bind(_ => Fault.Unless(Grasshopper2.Arithmetic.AddRepository(repository) > 0, RhinoReason.Declined, marker)))).As()
           from host in IO.lift(Try.lift(() => typeof(ParameterHost<,>).MakeGenericType(typeof(TypeParameter<,>).MakeGenericType(marker, typeof(T)), typeof(T))).Run()
               .MapFail(inner => Fault.Of(RhinoReason.Mismatched, marker, inner: inner)))
           from entered in IO.lift(() => s_entries.AddOrUpdate(typeof(T), (this, host)))
           select host;
}

public sealed record TextForm<T>(Func<T, string> Format, Func<string, string, Option<T>, Fin<T>> Parse) where T : notnull {
    public Seq<string> Constructors { get; init; }

    public static Option<TextForm<T>> Derived { get; } = DerivedDefaults<T>.Text;
}

public sealed record GeometryRole<T>(Func<T, Seq<GeometryBase>> Parts, Func<T, Transform, T> Transformed, Func<T, SpaceMorph, Fin<T>> Morphed) {
    public Set<Metric> Metrics { get; init; }
    public Option<Action<Pear<T>, DisplayBag>> Draw { get; init; }
    public Func<Pear<T>, ObjectAttributes, ObjectAttributes> Attributes { get; init; } = static (_, attributes) => attributes;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DerivedDefaults<T> where T : notnull {
    private static readonly StateShape s_shape = StateShape.Of<T>();

    // --- [KEYS]

    internal static Option<Metadata.Keyed> Keyed { get; } = ShapeArchive.Keyed(typeof(T));

    internal static Option<ITypeAssistant> KeyAssistant => Keyed.Bind(static keyed => Optional(TypeAssistantServer.FindByType(keyed.KeyType)));

    // --- [IDENTITY]

    internal static Option<IIcon> Icon => Optional(AbstractIcon.FromResource(typeof(T))) || KeyAssistant.Map(static key => key.Icon);

    internal static (string Primary, string Secondary) Described(Pear<T> pear)
        => Keyed.Bind(keyed => KeyAssistant.Map(key => (Assistant: key, Key: Garden.IPear(keyed.GetKey(pear.Item), pear.Meta))))
            .Map(static held => (held.Assistant.DescribePrimary(held.Key), held.Assistant.DescribeSecondary(held.Key)))
            .IfNone(() => s_shape switch {
                StateShape.Choice { Items: var items } => (items.Find(item => Equals(item.Item, pear.Item)).Map(static item => item.Name).IfNone(() => Worded(pear.Item)), Naming.Format<T>()),
                StateShape.Cases { Variants: var variants } => variants
                    .Find(variant => variant.Shape.Type == pear.Item.GetType())
                    .Map(variant => (variant.Name, Listed(variant.Shape, pear.Item)))
                    .IfNone(() => (Worded(pear.Item), Naming.Format<T>())),
                StateShape.Record => (Naming.Format<T>(casing: Prose.GrammarCasing.Upper), Listed(s_shape, pear.Item)),
                StateShape.Value or StateShape.Sequence or StateShape.Maybe => (Worded(pear.Item), Naming.Format<T>()),
            });

    // --- [TEXT]

    internal static Option<TextForm<T>> Text
        => Keyed.Map(static keyed => new TextForm<T>(
                value => KeyAssistant.Map(key => key.Format(keyed.GetKey(value))).IfNone(() => Worded(value)),
                (_, text, _) => KeyAssistant.ToFin(Fault.Of(RhinoReason.Missing, keyed.KeyType)).Bind(key => key.Parse(null, text, null) switch {
                    { Success: true, Value: { } parsed } => ShapeArchive.FromKey(keyed, parsed).Bind(static made => Conversions.Cast<T>(made, typeof(T))),
                    var refused => Fault.Of(RhinoReason.Unreadable, text, inner: Error.New(refused.Error)),
                })))
            || s_shape switch {
                StateShape.Choice { Items: var items } => Some(new TextForm<T>(
                    value => items.Find(item => Equals(item.Item, value)).Map(static item => item.Name).IfNone(() => Worded(value)),
                    (_, text, _) => items.Find(item => string.Equals(item.Name, text.Trim(), StringComparison.OrdinalIgnoreCase))
                        .Bind(static item => item.Item is T value ? Some(value) : None)
                        .ToFin(Fault.Of(RhinoReason.Unreadable, text)))),
                StateShape.Value or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Maybe => None,
            }
            || Implemented(typeof(ISpanParsable<>))
                .Filter(static _ => typeof(T).IsAssignableTo(typeof(IFormattable)))
                .Bind(static Option<TextForm<T>> (_) => ((Func<Option<TextForm<int>>>)Parsed<int>).Method.GetGenericMethodDefinition().MakeGenericMethod(typeof(T)).Invoke(null, null) switch {
                    Option<TextForm<T>> form => form,
                    _ => None,
                });

    internal static Option<Func<T, T, int>> Sort
        => typeof(T).IsAssignableTo(typeof(IComparable<T>))
            ? Some<Func<T, T, int>>(Comparer<T>.Default.Compare)
            : Keyed.Map(static keyed => new Func<T, T, int>((left, right) => KeyAssistant.Map(key => key.Sort(keyed.GetKey(left), keyed.GetKey(right))).IfNone(0)));

    // --- [VALUES]

    internal static Seq<Preset<T>> Presets
        => s_shape switch {
            StateShape.Choice { Items: var items } => items.Choose(static item => item.Item is T value ? Some(new Preset<T>(item.Name, value)) : None),
            StateShape.Value or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Maybe => [],
        };

    internal static Func<T, T> Copied { get; } = typeof(T).IsAssignableTo(typeof(GeometryBase))
        ? static value => value is GeometryBase geometry && geometry.Duplicate() is T copy ? copy : value
        : Property.Derived<T>()
            .Choose(static leaf => toSeq(leaf.GetType().GetGenericArguments()).Last
                .Filter(static member => member.IsAssignableTo(typeof(GeometryBase)))
                .Bind(member => ((Func<Property<T, GeometryBase>, Func<T, T>>)Duplicating).Method.GetGenericMethodDefinition().MakeGenericMethod(member).Invoke(null, [leaf]) switch {
                    Func<T, T> copy => Some(copy),
                    _ => None,
                }))
            .Fold<Func<T, T>>(static value => value, static (copy, next) => value => next(copy(value)));

    // --- [CONTROLS]

    internal static Option<Func<Parameter<T>, Control>> Control
        => from contract in Implemented(typeof(IMinMaxValue<>))
           let ends = typeof(T).GetInterfaceMap(contract)
           from low in Bound(ends, contract, nameof(IMinMaxValue<int>.MinValue))
           from high in Bound(ends, contract, nameof(IMinMaxValue<int>.MaxValue))
           select new Func<Parameter<T>, Control>(parameter => {
               Guid gesture = Guid.NewGuid();
               UiNumber standard = UiNumber.Standard(decimal.CreateSaturating(low), decimal.CreateSaturating(high));
               UiNumber limits = Integral ? standard.WithDecimals(0) : standard;
               Seq<decimal> current = toSeq(parameter.PersistentData.NonNullItems).Choose(static value => Domain.Number(value)).Map(static number => decimal.CreateSaturating(number));
               SliderControl slider = new(limits);
               slider.Values.Assign(current.IsEmpty ? Seq(limits.Value) : current);
               slider.SliderValueChanged += (_, _) => ignore(Session.Run(
                   IO.lift(() => toSeq(slider.Values.AllValues)
                           .Traverse(number => Domain.Numbered<T>(None, (double)number).IfNone(() => Fault.Of(RhinoReason.OutOfRange, number)))
                           .As())
                       .Bind(picked => unless(picked.IsEmpty, IO.lift(() => {
                           parameter.AddUndoRecord(new VerbNoun("Set", parameter.Nomen.Name), new PersistentDataAction(parameter, gesture));
                           parameter.PersistentData = Garden.TreeFromPears(
                               (parameter.PersistentData.PathCount > 0 ? parameter.PersistentData.Paths : Paths.Zero).First,
                               picked.Map(static value => Garden.Pear(value)));
                           parameter.Document?.Solution.DelayedExpire(parameter);
                       })).As())));
               return slider;
           });

    // --- [SHAPES]

    private static bool Integral => Type.GetTypeCode(Keyed.Map(static keyed => keyed.KeyType).IfNone(typeof(T))) is >= TypeCode.SByte and <= TypeCode.UInt64;

    private static Option<Type> Implemented(Type definition)
        => toSeq(typeof(T).GetInterfaces()).Find(held => held.IsConstructedGenericType && held.GetGenericTypeDefinition() == definition && held.GenericTypeArguments[0] == typeof(T));

    private static Option<double> Bound(InterfaceMapping ends, Type contract, string end)
        => Optional(contract.GetProperty(end)?.GetMethod)
            .Bind(read => toSeq(ends.InterfaceMethods).Zip(toSeq(ends.TargetMethods)).Find(pair => pair.First == read))
            .Bind(static pair => Optional(pair.Second.Invoke(null, null)))
            .Bind(static held => held is T value ? Domain.Number(value) : None);

    private static string Worded(object value)
        => Optional(TypeAssistantServer.FindByValue(value)).Filter(static assistant => assistant.Type != typeof(T)).Map(assistant => assistant.Format(value))
            .IfNone(() => string.Create(CultureInfo.InvariantCulture, $"{value}"));

    private static string Listed(StateShape shape, object owner)
        => shape switch {
            StateShape.Record { Members: var members } => string.Join(", ", members.Choose(member => ShapeArchive.Member(owner, member).Map(value => $"{member.Name} {Worded(value)}"))),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Maybe => Worded(owner),
        };

    private static Option<TextForm<TValue>> Parsed<TValue>() where TValue : notnull, ISpanParsable<TValue>, IFormattable
        => new TextForm<TValue>(
            static value => value.ToString(null, CultureInfo.InvariantCulture),
            static (_, text, _) => TValue.TryParse(text.AsSpan().Trim(), CultureInfo.InvariantCulture, out TValue? parsed) && parsed is { } held
                ? held
                : Fault.Of(RhinoReason.Unreadable, text));

    private static Func<T, T> Duplicating<TMember>(Property<T, TMember> leaf) where TMember : notnull
        => leaf.Write
            .Map(write => new Func<T, T>(state => leaf.Read(state)
                .Bind(value => value is GeometryBase geometry && geometry.Duplicate() is TMember copy ? write(state, copy).ToOption() : None)
                .IfNone(state)))
            .IfNone(static state => state);
}
