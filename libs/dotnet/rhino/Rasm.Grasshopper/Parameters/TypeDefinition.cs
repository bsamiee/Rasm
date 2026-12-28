using System.Globalization;
using System.Numerics;
using Eto.Forms;
using Grasshopper2;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.Parsing;
using Grasshopper2.Types;
using Grasshopper2.Types.Assistant;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.Slider;
using Grasshopper2.Undo;
using Rasm.Editing.Properties;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using SuperLinq;

namespace Rasm.Grasshopper.Parameters;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Metric {
    public static readonly Metric Length = new(static parts => Mass(
        LengthMassProperties.Compute(parts.Choose(static part => Optional(part as Curve))),
        static mass => (mass.Length, mass.Centroid)));

    public static readonly Metric Area = new(static parts => Mass(AreaMassProperties.Compute(parts), static mass => (mass.Area, mass.Centroid)));

    public static readonly Metric Volume = new(static parts => Mass(VolumeMassProperties.Compute(parts), static mass => (mass.Volume, mass.Centroid)));

    [UseDelegateFromConstructor]
    public partial Option<(double Size, Point3d Centroid)> Measured(Seq<GeometryBase> parts);

    private static Option<(double Size, Point3d Centroid)> Mass<TMass>(TMass? mass, Func<TMass, (double Size, Point3d Centroid)> read) where TMass : class, IDisposable
        => Optional(mass).Map(held => {
            using TMass owned = held;
            return read(owned);
        });
}

public abstract record TypeDefinition(Guid Id) {
    internal sealed record Installation(Type Host, Seq<(object Subject, Func<Fin<Unit>> Add)> Steps);

    internal static class Binding<TMarker> where TMarker : IDefined<TypeDefinition> {
        private static readonly Atom<Option<Installation>> s_plan = Atom(Option<Installation>.None);
        private static readonly Atom<int> s_done = Atom(0);
        internal static TypeDefinition Definition { get; } = TMarker.Definition;

        private static Fin<Installation> Plan => s_plan.Value.Match<Fin<Installation>>(Some: static ready => ready, None: Definition.Prepare<TMarker>);

        internal static Fin<Unit> Check() {
            lock (s_registration) {
                return Plan.Map(static _ => unit);
            }
        }

        internal static Fin<(Type Host, Guid Id)> Register() {
            lock (s_registration) {
                return Plan.Map(static prepared => ignore(s_plan.Swap(_ => Some(prepared))).Return(prepared))
                    .Bind(static plan => plan.Steps.Skip(s_done.Value).FoldM(s_done.Value, (done, step) => Try.lift(step.Add).Run()
                        .MapFail(error => Fault.Of(RhinoReason.Declined, (step.Subject, Installed: plan.Steps.Take(done).Map(static item => item.Subject).Strict()), inner: error))
                        .Map(static _ => s_done.Swap(static count => count + 1))).As()
                        .Map(_ => (plan.Host, Definition.Id)));
            }
        }
    }

    private static readonly Lock s_registration = new();

    internal abstract Fin<Installation> Prepare<TMarker>() where TMarker : IDefined<TypeDefinition>;

    internal static Option<DeclaredAssistant<T>> Assistant<T>() where T : notnull => Optional(TypeAssistantServer.Find<T>() as DeclaredAssistant<T>);

    internal static Option<TypeDefinition<T>> Declared<T>() where T : notnull => Assistant<T>().Map(static assistant => assistant.Definition);

    internal static string Explained<T>(string? info) where T : notnull
        => string.Join(System.Environment.NewLine, Conversions.Present(info).ToSeq() + Assistant<T>().Map(static assistant => assistant.Accepts).IfNone([]));

    internal static Seq<(GeometryBase Shape, bool HasMaterial)> Placed(ModelPart part, Transform motion)
        => part.Shape switch {
            GeometryBase shape => [(motion.IsIdentity ? shape : Moved(shape, motion), part.Material.IsSome || !part.Faces.IsEmpty)],
            BlockPlacement { Block: var block, Motion: var placed } => block.Members.Bind(member => Placed(member, motion * placed)),
        };

    private static GeometryBase Moved(GeometryBase shape, Transform motion) {
        GeometryBase copy = shape.Duplicate();
        _ = copy.Transform(motion);
        return copy;
    }

    public static Option<Func<Parameter<T>, Control>> Slider<T>() where T : notnull, IMinMaxValue<T> => DerivedDefaults<T>.Ranged(T.MinValue, T.MaxValue);
}

public sealed record TypeDefinition<T>(Guid Id) : TypeDefinition(Id) where T : notnull {
    private static readonly Func<Pear<T>, Seq<ModelPart>> s_undeclared = static _ => [];

    private Option<TextForm<T>>? SuppliedText { get; init; }

    public Option<(string Singular, string Plural, string Article)> Name { get; init; }
    public Option<IIcon> Icon { get; init; } = DerivedDefaults<T>.Icon;
    public Func<Pear<T>, (string Primary, string Secondary)> Description { get; init; } = DerivedDefaults<T>.Described;
    public Option<Func<Pear<T>, IValueDisplay>> Display { get; init; }
    public Func<T, Option<string>> Invalid { get; init; } = static _ => None;
    public Option<TextForm<T>> Text { get => SuppliedText ?? DerivedDefaults<T>.Text(Presets); init => SuppliedText = value; }
    public StoredForm<T> Storage { get; init; } = StoredForm.Of<T>();
    public Option<Func<T, T>> Copy { get; init; }
    public Option<Func<T, T, int>> Sort { get; init; } = DerivedDefaults<T>.Sort;
    public Func<Pear<T>, Seq<ModelPart>> Parts { get; init; } = s_undeclared;
    public Option<GeometryRole<T>> Geometry { get; init; }
    public Option<Func<T, Curve>> Curve { get; init => field = value.Map(static project => memo(project)); }
    public Option<Func<T, Brep>> Surface { get; init => field = value.Map(static project => memo(project)); }
    public Option<Func<Pear<T>, RhinoDoc, Fin<Option<IPear>>>> Link { get; init; }
    public Option<Func<Option<Pear<T>>, IO<Option<Pear<T>>>>> Pick { get; init; }
    public Seq<Conversion> Conversions { get; init; }
    public Seq<Preset<T>> Presets { get; init; } = DerivedDefaults<T>.Presets;
    public Option<Func<Parameter<T>, Control>> Control { get; init; }
    public Option<Type> Algebra { get; init; }
    public Func<ParameterDefinition<T>, ParameterDefinition<T>> Parameter { get; init; } = static parameter => parameter;

    internal bool HasParts => !ReferenceEquals(Parts, s_undeclared);

    internal bool HasGeometry => HasParts || Curve.IsSome || Surface.IsSome;

    internal Seq<GeometryBase> Shapes(Pear<T> pear)
        => HasParts
            ? Parts(pear).Bind(static part => Placed(part, Transform.Identity)).Map(static placed => placed.Shape).Strict()
            : (Surface.Map(surface => Seq<GeometryBase>(surface(pear.Item))) || Curve.Map(curve => Seq<GeometryBase>(curve(pear.Item)))).IfNone([]);

    internal bool Measures(Metric metric)
        => Geometry.Match(Some: role => role.Metrics.Contains(metric),
            None: () => metric == Metric.Length ? Curve.IsSome && Surface.IsNone : Surface.IsSome);

    internal override Fin<Installation> Prepare<TMarker>() {
        Option<TextForm<T>> text = Text;
        return from valid in Fault.Unless(Algebra.ForAll(static type => type.IsAssignableTo(typeof(ArithmeticRepository))), RhinoReason.Mismatched, Algebra)
               from constructors in text.Traverse(static form => form.Named).As().Map(static names => names.IfNone([]))
               from available in Fault.Unless(TypeAssistantServer.Find<T>() is null or { IsReimplementation: true }
                   && (Curve.IsNone || TypeAssistantServer.FindCurveAssistantByType(typeof(T)) is null or { IsReimplementation: true })
                   && (Surface.IsNone || TypeAssistantServer.FindSurfaceAssistantByType(typeof(T)) is null or { IsReimplementation: true }),
                   RhinoReason.Taken, typeof(T))
               from keyed in Fault.Unless(DerivedDefaults<T>.Keyed.IsNone || DerivedDefaults<T>.KeyAssistant.IsSome, RhinoReason.Missing, typeof(TMarker))
               from conversions in DerivedConversions.Of(this)
               from factory in ObjectDeclaration<TypeParameter<TMarker, T>>.Factory()
               from identified in Fault.Unless(Id != Guid.Empty && factory.Definition.Id == Id, RhinoReason.Mismatched, (factory.Host, Id))
               from free in Fault.Unless(GrasshopperIO.IO.ResolveType(Id) is not { } claimed || claimed == factory.Host, RhinoReason.Taken, (factory.Host, Id))
               select new Installation(factory.Host, [
                   .. Algebra.ToSeq().Map(static (object, Func<Fin<Unit>>) (repository) =>
                       (repository, () => Fault.Unless(Arithmetic.AddRepository(repository) > 0, RhinoReason.Declined, repository))),
                   .. conversions.Routes.Map(static (object, Func<Fin<Unit>>) (conversion) => (conversion.Route, conversion.Register)),
                   .. Curve.ToSeq().Map(static (object, Func<Fin<Unit>>) (curve) =>
                       (typeof(ICurveAssistant), () => Fault.Unless(TypeAssistantServer.Register(new DeclaredCurveAssistant<T>(curve)), RhinoReason.Declined, typeof(TMarker)))),
                   .. Surface.ToSeq().Map(static (object, Func<Fin<Unit>>) (surface) =>
                       (typeof(ISurfaceAssistant), () => Fault.Unless(TypeAssistantServer.Register(new DeclaredSurfaceAssistant<T>(surface)), RhinoReason.Declined, typeof(TMarker)))),
                   (typeof(Naming), () => Name.Match(
                       Some: static name => Naming.AddName(typeof(T), name.Singular, name.Plural, name.Article),
                       None: static () => Naming.AddName(typeof(T)))),
                   (typeof(ITypeAssistant), () => Fault.Unless(TypeAssistantServer.Register(new DeclaredAssistant<T>(this, text, constructors,
                       conversions.Listed.Filter(static conversion => conversion.Target == typeof(T)).Strict(),
                       static (nomen, access) => new ParameterHost<TypeParameter<TMarker, T>, T>(nomen, access))), RhinoReason.Declined, typeof(TMarker))),
               ]);
    }
}

public sealed record TextForm<T>(Func<T, string> Format, Func<string, string, Option<T>, Fin<T>> Parse) where T : notnull {
    public Seq<string> Constructors { get; init => field = value.Map(static name => name.Trim()).Strict(); }

    internal Fin<Seq<string>> Named
        => from names in Conversions.Unique(Constructors switch {
               { IsEmpty: true } => [typeof(T).Name.Split('`', 2)[0]],
            var declared => declared,
        }, static name => name, StringComparer.OrdinalIgnoreCase)
           from valid in names.Traverse(static name => name.IsVariableName(out string invalid)
               ? Fault.Unless(TypeAssistantServer.FindConstructor(name) is null, RhinoReason.Taken, name)
               : Fault.Of(RhinoReason.Invalid, name, inner: Error.New(invalid))).As()
           select names;

    internal static Result<T> Failed(Error refusal, string text)
        => refusal.FoldM(static leaf => leaf is Fault<RhinoReason> { Subject: ValueTuple<string, int, int>(_, var start, var after) } spanned
                ? Seq((Message: spanned.Inner.Map(static cause => cause.Message) || spanned.Reason.Map(static reason => reason.Message), Start: start, After: after))
                : []).As().Head
            .Map(spanned => Result<T>.Fail(spanned.Message.IfNone(refusal.Message), text, spanned.Start, spanned.After))
            .IfNone(() => Result<T>.Fail(refusal.Message, text, 0, text.Length));
}

public sealed record GeometryRole<T>(Func<T, Transform, T> Transformed, Func<T, SpaceMorph, Fin<T>> Morphed) {
    public HashSet<Metric> Metrics { get; init; }
    public Option<Action<Pear<T>, DisplayBag>> Draw { get; init; }

    internal T Copied(T instance) => Transformed(instance, Transform.Identity);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class TextForm {
    public static TextForm<T> Parsed<T>() where T : notnull, ISpanParsable<T>, IFormattable
        => new(
            static value => value.ToString(format: null, CultureInfo.InvariantCulture),
            static (_, text, _) => T.TryParse(text.AsSpan().Trim(), CultureInfo.InvariantCulture, out T? parsed) && parsed is { } held
                ? held
                : Refused(RhinoReason.Unreadable, text, 0, text.Length));

    internal static Error Refused(RhinoReason reason, string text, int start, int after, Option<Error> inner = default) => Fault.Of(reason, (Text: text, Start: start, After: after), inner: inner);
}

internal static class DerivedDefaults<T> where T : notnull {
    private static readonly StateShape s_shape = StateShape.Of<T>();
    private static readonly Seq<Func<T, T>> s_copies = typeof(T).IsAssignableTo(typeof(GeometryBase))
        ? []
        : Property.Derived<T>().Choose(static leaf => leaf.Open(new Duplicating(leaf))).Strict();

    // --- [KEYS]

    internal static Option<KeyForm> Keyed { get; } = ShapeArchive.Keyed(typeof(T));

    internal static Option<ITypeAssistant> KeyAssistant => Keyed.Bind(static keyed => Optional(TypeAssistantServer.FindByType(keyed.KeyType)));

    // --- [IDENTITY]

    internal static Option<IIcon> Icon => Optional(AbstractIcon.FromResource(typeof(T))) || KeyAssistant.Map(static key => key.Icon);

    internal static (string Primary, string Secondary) Described(Pear<T> pear)
        => KeyAssistant
            .Bind(key => Keyed.Bind(keyed => keyed.Key(pear.Item).ToOption()).Map(held => Garden.IPear(held, pear.Meta)).Map(held => (key.DescribePrimary(held), key.DescribeSecondary(held))))
            .IfNone(() => s_shape switch {
                StateShape.Record => (Naming.Format<T>(casing: Prose.GrammarCasing.Upper), Listed(s_shape, pear.Item)),
                StateShape.Cases cases => (Named(pear.Item), cases.Unmarshal(pear.Item).Map(row => Listed(StateShape.Of(row.Payload.GetType()), row.Payload)).IfNone(() => Worded(pear.Item))),
                StateShape.Value or StateShape.Choice or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => (Named(pear.Item), Naming.Format<T>()),
            });

    // --- [TEXT]

    internal static Option<T> Choice(Seq<Preset<T>> presets, string text) => Chosen(presets, text.Trim());

    private static Option<T> Chosen(Seq<Preset<T>> presets, string name)
        => presets.Find(preset => string.Equals(preset.Name, name, StringComparison.Ordinal)).Map(static preset => preset.Value)
            || presets.Filter(preset => string.Equals(preset.Name, name, StringComparison.OrdinalIgnoreCase)
                || string.Equals(preset.Info, name, StringComparison.OrdinalIgnoreCase)) switch {
                    [var only] => Some(only.Value),
                    _ => None,
                };

    internal static Option<TextForm<T>> Text(Seq<Preset<T>> presets)
        => Keyed.Map(static keyed => new TextForm<T>(
                value => KeyAssistant.Bind(key => keyed.Key(value).ToOption().Map(key.Format)).IfNone(() => Worded(value)),
                (constructor, text, existing) => KeyAssistant.ToFin(Fault.Of(RhinoReason.Missing, keyed.KeyType))
                    .Bind(key => key.Parse(
                        key.Constructors.Contains(constructor, StringComparer.OrdinalIgnoreCase) ? constructor : null,
                        text,
                        existing.Bind(value => keyed.Key(value).ToOption()).Map(static held => Garden.IPear(held)).ValueUnsafe()) switch {
                        { Success: true, Value: { } parsed } accepted => keyed.FromKey(parsed)
                            .Bind(static made => Conversions.Cast<T>(made, typeof(T)))
                            .MapFail(error => TextForm.Refused(RhinoReason.Invalid, text, accepted.Start, accepted.After, error)),
                            var refused => TextForm.Refused(RhinoReason.Unreadable, text, refused.Start, refused.After, Error.New(refused.Error)),
                        })))
            || (s_shape is not StateShape.Choice || presets.IsEmpty ? None : Some(new TextForm<T>(
                value => presets.Find(preset => Equals(preset.Value, value)).Map(static preset => preset.Name).IfNone(() => Worded(value)),
                (_, text, _) => Choice(presets, text).ToFin(TextForm.Refused(RhinoReason.Unreadable, text, 0, text.Length)))));

    internal static Option<Func<T, T, int>> Sort
        => typeof(T).IsAssignableTo(typeof(IComparable<T>)) || typeof(T).IsAssignableTo(typeof(IComparable))
            ? Some(new Func<T, T, int>(System.Collections.Generic.Comparer<T>.Default.Compare))
            : Keyed.Map(static keyed => new Func<T, T, int>((left, right) => KeyAssistant
                .Bind(key => (from first in keyed.Key(left) from second in keyed.Key(right) select key.Sort(first, second)).ToOption())
                .IfNone(0)));

    // --- [VALUES]

    internal static Seq<Preset<T>> Presets { get; } = s_shape switch {
        StateShape.Choice { Items: var items } => items.Choose(static item => item.Item is T value ? Some(new Preset<T>(item.Identifier, item.Name, value)) : None).Strict(),
        StateShape.Value or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
    };

    internal static T Copied(T value) => value is GeometryBase geometry && geometry.Duplicate() is T copy ? copy : s_copies.Fold(value, static (held, next) => next(held));

    // --- [CONTROLS]

    internal static Option<Func<Parameter<T>, Control>> Ranged(T lowest, T highest)
        => from low in Domain.Number(lowest).Filter(double.IsFinite)
           from high in Domain.Number(highest).Filter(high => double.IsFinite(high) && high >= low)
           let standard = UiNumber.Standard(decimal.CreateSaturating(low), decimal.CreateSaturating(high))
           let limits = Type.GetTypeCode(Keyed.Map(static keyed => keyed.KeyType).IfNone(typeof(T))) is >= TypeCode.SByte and <= TypeCode.UInt64 ? standard.WithDecimals(0) : standard
           select new Func<Parameter<T>, Control>(parameter => Slider(parameter, limits));

    private static SliderControl Slider(Parameter<T> parameter, UiNumber limits) {
        Atom<Guid> gesture = Atom(Guid.NewGuid());
        SliderControl slider = new(limits) { Enabled = !parameter.IsDriven() };
        slider.Values.Assign(toSeq(parameter.PersistentData.NonNullItems).Choose(static value => Domain.Number(value).Filter(double.IsFinite))
            .Map(static number => decimal.CreateSaturating(number)) switch {
            { IsEmpty: true } => Seq(limits.Value),
                var current => current,
            });
        slider.SliderValueChanged += (_, change) => ignore(Session.Run(IO.env.Bind(environment => parameter.Edit(
            tree => Reconciled(tree, change.Slider.Limits, toSeq(change.Slider.Values.AllValues).Strict(), environment.Token),
            new VerbNoun("Set", parameter.Nomen.Name), gesture.Value))));
        slider.MouseUp += (_, _) => ignore(gesture.Swap(static _ => Guid.NewGuid()));
        return slider;
    }

    private static Fin<Tree<T>> Reconciled(Tree<T> tree, UiNumber limits, Seq<decimal> picked, CancellationToken cancellationToken)
        => picked switch {
            [] when tree.ItemCount is 0 => tree,
            [] => tree.ConvertPears<T>(static _ => null, token: cancellationToken),
            [var shared] when tree.ItemCount > 0 && tree.NonNullItems.All(item => Stepped(limits, item).Exists(number => number == shared)) => tree,
            [var shared] when tree.ItemCount > 0 => tree.MapItems(item => Numbered(Some(item), shared), cancellationToken),
            _ => Reconciled(tree,
                toSeq(toSeq(tree.EnumerateLeaves()).Choose(leaf => Optional(leaf.Pear).Bind(pear => Stepped(limits, pear.Item)).Map(number => (Leaf: leaf, Number: number)))
                    .IndexBy(static row => row.Number)).Map(static row => (row.item.Leaf, Key: (row.index, row.item.Number))).Strict(),
                toSeq(picked.IndexBy(static number => number)).Strict()),
        };

    private static Fin<Tree<T>> Reconciled(Tree<T> tree, Seq<(Leaf<T> Leaf, (int Index, decimal Number) Key)> prior, Seq<(int Index, decimal Number)> next)
        => Placed(tree, toSeq(prior.ExceptBy(next, static row => row.Key)).Map(static row => row.Leaf).Strict(), toSeq(next.Except(prior.Map(static row => row.Key))));

    private static Fin<Tree<T>> Placed(Tree<T> tree, Seq<Leaf<T>> vacant, Seq<(int Index, decimal Number)> placed)
        => from added in placed.Map((row, index) => (row.Number, Current: vacant.At(index).Map(static leaf => leaf.Pear.Item)))
               .Traverse(row => Numbered(row.Current, row.Number)).As()
           from edited in tree.EditSites(vacant.Map((leaf, index) => (leaf.Site, added.At(index)
               .Map(value => Garden.Pear(value, leaf.Pear.Meta)).ValueUnsafe())))
           select added.Count > vacant.Count ? edited.Add(edited.Paths.Last ?? Grasshopper2.Data.Path.Zero, added.Skip(vacant.Count)) : edited;

    private static Option<decimal> Stepped(UiNumber limits, T value)
        => Domain.Number(value).Filter(double.IsFinite).Map(number => limits.ProcessValue(decimal.CreateSaturating(number)));

    private static Fin<T> Numbered(Option<T> current, decimal number)
        => Domain.Numbered(current, (double)number).IfNone(() => Fault.Of(RhinoReason.OutOfRange, number));

    // --- [SHAPES]

    private static string Named(T value) => s_shape.Named(value).IfNone(() => Worded(value));

    private static string Worded(object value)
        => Optional(TypeAssistantServer.FindByValue(value)).Filter(static assistant => assistant.Type != typeof(T)).Map(assistant => assistant.Format(value))
            .IfNone(() => string.Create(CultureInfo.InvariantCulture, $"{value}"));

    private static string Listed(StateShape shape, object owner)
        => shape switch {
            StateShape.Record { Members: var members } => string.Join(", ", members.Choose(member => ShapeArchive.Held(member, owner).Map(value => $"{member.Name} {Worded(value)}"))),
            StateShape.Value or StateShape.Choice or StateShape.Cases or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => Worded(owner),
        };

    private sealed record Duplicating(Property<T> Leaf) : IShapeReader<Option<Func<T, T>>> {
        public Option<Func<T, T>> Read<TMember>() where TMember : notnull
            => (Leaf, typeof(TMember).IsAssignableTo(typeof(GeometryBase))) switch {
                (Property<T, TMember> { Write: { IsSome: true } write } typed, true) => write.Map(set => new Func<T, T>(state => typed.Read(state)
                    .Bind(value => value is GeometryBase geometry && geometry.Duplicate() is TMember copy ? set(state, copy).ToOption() : None)
                    .IfNone(state))),
                _ => None,
            };
    }
}
