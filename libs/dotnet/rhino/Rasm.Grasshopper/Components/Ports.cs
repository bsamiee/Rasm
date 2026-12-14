using System.Globalization;
using System.Runtime.CompilerServices;
using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.Parsing;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Types.Linguistic;
using Grasshopper2.Types.Numeric;
using Grasshopper2.UI;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Skinning;
using Grasshopper2.UI.Toolbar;
using Grasshopper2.Undo;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Widgets;
using Rasm.Traversals;
using static UnitsNet.Length;

namespace Rasm.Grasshopper.Components;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Modularity(string Category, Color Colour, bool Hidden);

public sealed record Port<T>(AbstractParameter Parameter, Access Access, Requirement Requirement, Func<IDataAccess, int, Fin<T>> Read, Action<IDataAccess, int, T> Write) {
    public Seq<Guid> Pins { get; init; }

    public Port<TOut> Map<TOut>(Func<IDataAccess, T, Fin<TOut>> read, Func<IDataAccess, TOut, T> write)
        => new(Parameter, Access, Requirement, (access, at) => Read(access, at).Bind(value => read(access, value)), (access, at, value) => Write(access, at, write(access, value))) { Pins = Pins };
}

internal sealed record PortSide(Seq<IParameter> Saved, Action<IParameter, Requirement, Option<Modularity>> Add, Func<IParameter, int> IndexOf) {
    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_IoKey")]
    internal static extern string VisibleKey(ModularList list);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Port {

    // --- [ITEMS]

    public static Port<T> Item<T>(Parameter<T> parameter) where T : notnull => Single<T>(parameter);

    public static Port<T> Item<T>(Parameter parameter) where T : notnull => Single<T>(parameter);

    public static Port<Pear<T>> Pear<T>(Parameter<T> parameter) where T : notnull
        => new(parameter, Access.Item, Requirement.MustExist,
            static (access, at) => Present(access, at, access.GetPear(at, out Pear<T> pear), pear),
            static (access, at, pear) => access.SetPear(at, pear));

    public static Port<Option<T>> Maybe<T>(Parameter<T> parameter) where T : notnull
        => new(parameter, Access.Item, Requirement.MayBeMissing,
            static (access, at) => Conversions.Present(access.GetItem(at, out T item), item),
            static (access, at, value) => value.Iter(item => access.SetItem(at, item)));

    public static Port<TEnum> Choice<TEnum>(Parameter<int> parameter, TEnum initial) where TEnum : struct, Enum {
        parameter.Presets.AddEnum<TEnum>();
        return new(parameter.Set(Number(initial)), Access.Item, Requirement.MustExist,
            static (access, at) => Present(access, at, access.GetItem(at, out TEnum choice), choice),
            static (access, at, choice) => access.SetItem(at, Number(choice)));

        static int Number(TEnum choice) => Convert.ToInt32(choice, CultureInfo.InvariantCulture);
    }

    public static Port<UnitsNet.Length> Length(Parameter<double> parameter)
        => Item(parameter).Map(
            static (access, value) => Fin.Succ(FromMeters(Quantities.Exact(value / Meters(access)))),
            static (access, length) => length.Meters.ToDouble() * Meters(access)) with { Pins = [UnitSystemPin.Id] };

    private static double Meters(IDataAccess access) {
        access.GetUnitScaling(Rhino.UnitSystem.Meters, out double scale);
        return scale;
    }

    private static Port<T> Single<T>(AbstractParameter parameter) where T : notnull
        => new(parameter, Access.Item, Requirement.MustExist,
            static (access, at) => Present(access, at, access.GetItem(at, out T item), item),
            static (access, at, value) => access.SetItem(at, value));

    private static Fin<T> Present<T>(IDataAccess access, int at, bool present, T value)
        => present ? value : Fault.Of(RhinoReason.Missing, access.NameIn(at));

    // --- [COLLECTIONS]

    public static Port<Seq<T>> List<T>(Parameter<T> parameter) where T : notnull
        => new(parameter, Access.Twig, parameter.Requirement,
            static (access, at) => access.GetTwig(at, out Twig<T> twig) ? toSeq(twig.NonNullItems).Strict() : Seq<T>(),
            static (access, at, values) => access.SetTwig(at, values.ToArray()));

    public static Port<Twig<T>> Twig<T>(Parameter<T> parameter) where T : notnull
        => new(parameter, Access.Twig, parameter.Requirement,
            static (access, at) => access.GetTwig(at, out Twig<T> twig) ? twig : Garden.TwigEmpty<T>(),
            static (access, at, twig) => access.SetTwig(at, twig));

    public static Port<Tree<T>> Tree<T>(Parameter<T> parameter) where T : notnull
        => new(parameter, Access.Tree, parameter.Requirement,
            static (access, at) => access.GetTree(at, out Tree<T> tree) ? tree : Garden.TreeEmpty<T>(),
            static (access, at, tree) => access.SetTree(at, tree));
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Ports {

    // --- [STATE]

    private readonly PortSide _inputs;
    private readonly PortSide _outputs;
    private Seq<IParameter> _restored;
    private Seq<IO<Unit>> _attachments;
    private Option<EnvIO> _attachment;

    internal Ports(DefinedComponent owner, Func<Ports, Func<IDataAccess, Fin<Unit>>> define) {
        Owner = owner;
        ModularInputAdder input = new(new InputAdder(owner));
        ModularOutputAdder output = new(new OutputAdder(owner));
        _inputs = new PortSide(
            toSeq(owner.Parameters.Inputs).Strict(),
            (parameter, requirement, modularity) => modularity.Match(
                Some: placed => (placed.Hidden ? input.AddHidden : (Action<IParameter, string, Color, Requirement?>)input.Add)(parameter, placed.Category, placed.Colour, requirement),
                None: () => input.RegularAdder.Add(parameter, requirement)),
            owner.Parameters.IndexOfInput);
        _outputs = new PortSide(
            toSeq(owner.Parameters.Outputs).Strict(),
            (parameter, _, modularity) => modularity.Match(
                Some: placed => (placed.Hidden ? output.AddHidden : (Action<IParameter, string, Color>)output.Add)(parameter, placed.Category, placed.Colour),
                None: () => output.RegularAdder.Add(parameter)),
            owner.Parameters.IndexOfOutput);
        _restored = _inputs.Saved + _outputs.Saved;
        owner.DocumentChanged += (_, args) => {
            _attachment.Iter(static scope => scope.Dispose());
            _attachment = Optional(args.NewDocument).Filter(_ => !_attachments.IsEmpty).Map(static _ => EnvIO.New(token: CancellationToken.None));
            _attachment.Iter(scope => Session.Run(IO.liftVAsync(_ => _attachments.MapM(static attached => attached).RunAsync(scope))));
        };
        Solve = define(this);
        _restored.Iter(orphan => {
            owner.Parameters.RemoveInput(orphan, undo: null);
            owner.Parameters.RemoveOutput(orphan, undo: null);
        });
        _restored = [];
    }

    internal DefinedComponent Owner { get; }

    internal Func<IDataAccess, Fin<Unit>> Solve { get; }

    internal System.Collections.Generic.HashSet<Guid> SupportedPins { get; } = [];

    internal Seq<Func<Option<BarItem>>> Rows { get; private set; }

    // --- [TOPOLOGY]

    internal Unit Restore(GrasshopperIO.IReader reader)
        => Seq((_inputs.Saved, List: Owner.ModularInputs), (_outputs.Saved, List: Owner.ModularOutputs)).Filter(side => reader.HasItem(PortSide.VisibleKey(side.List))).Iter(side =>
            side.Saved.Zip(toSeq(reader.BooleanArray(PortSide.VisibleKey(side.List)))).Iter(saved => {
                Action<int, ActionList?> toggle = saved.Second ? side.List.Show : side.List.Hide;
                toggle(side.List.IndexOf(saved.First), null);
            }));

    // --- [DECLARATIONS]

    public Func<IDataAccess, Fin<T>> Input<T>(Port<T> port, Option<Modularity> modularity = default) {
        AbstractParameter bound = Bound(port.Parameter, _inputs, port.Access, port.Requirement,
            modularity.Filter(_ => port.Requirement is Requirement.MayBeMissing || port.Parameter.PersistentDataWeak is { PathCount: > 0 }));
        SupportedPins.UnionWith(port.Pins);
        return access => port.Read(access, _inputs.IndexOf(bound));
    }

    public Func<IDataAccess, T, Unit> Output<T>(Port<T> port, Option<Modularity> modularity = default) {
        AbstractParameter bound = Bound(port.Parameter, _outputs, port.Access, port.Parameter.Requirement, modularity);
        SupportedPins.UnionWith(port.Pins);
        return fun((IDataAccess access, T value) => port.Write(access, _outputs.IndexOf(bound), value));
    }

    private TParameter Bound<TParameter>(TParameter declared, PortSide side, Access access, Requirement requirement, Option<Modularity> modularity) where TParameter : AbstractParameter {
        Seq<TParameter> candidates = toSeq(_restored.OfType<TParameter>()).Filter(held => held.GetType() == declared.GetType() && side.IndexOf(held) >= 0).Strict();
        TParameter bound = (candidates.Find(held => string.Equals(held.Nomen.Name, declared.Nomen.Name, StringComparison.Ordinal))
            || candidates.Find(held => !string.IsNullOrEmpty(held.UserName) && string.Equals(held.UserName, declared.UserName, StringComparison.Ordinal))).Match(
                Some: held => {
                    Optional(held.PresetsWeak).Iter(presets => presets.TryCopyFrom(declared.PresetsWeak));
                    return held;
                },
                None: () => {
                    side.Add(declared, requirement, modularity);
                    return declared;
                });
        _restored = _restored.Filter(held => !ReferenceEquals(held, bound)).Strict();
        bound.OverrideAccess(access);
        bound.Requirement = requirement;
        return bound;
    }

    // --- [WIDGETS]

    internal Seq<IWidgetDisplay> Widgets { get; private set; }

    public WidgetInput<TState> WidgetInput<TState, T>(Parameter<T> parameter, Func<TState, T> get, Func<TState, T, Fin<TState>> set) where T : notnull
        => WidgetInput<TState>.Of(Bound(parameter, _inputs, Access.Tree, Requirement.MayBeMissing, new Modularity("Values", OpenColor.Gray6, Hidden: true)), get, set);

    public Func<IDataAccess, TState, Fin<TState>> Widget<TState>(
        Func<WidgetState<TState>, Widget> definition, Func<TState, WidgetPresence> presence, params Seq<WidgetInput<TState>> widgetInputs)
        where TState : notnull {
        WidgetInstances<TState> instances = new(Owner, Widgets.Count, definition, presence, widgetInputs, _inputs.IndexOf);
        Widgets = Widgets.Add(instances);
        Attached(instances.Attached);
        ignore(GrasshopperIO.IO.RegisterRestorableType(typeof(KnobState)));
        return instances.Read;
    }

    public Unit Sliders() {
        WidgetSliders sliders = new(IO.lift(() => Widgets).Bind(Knob.All));
        return Body(sliders.Limits, (context, skin, _, box) => sliders.Paint(context, skin, box), Some<IResponsive>(sliders));
    }

    // --- [CONTEXT]

    public Func<IDataAccess, double> Units(Rhino.UnitSystem basis) {
        SupportedPins.Add(UnitSystemPin.Id);
        return access => {
            access.GetUnitScaling(basis, out double scale);
            return scale;
        };
    }

    public Func<IDataAccess, (double Absolute, double Relative, Angle Angular)> Tolerance() {
        SupportedPins.UnionWith([AbsoluteTolerancePin.Id, RelativeTolerancePin.Id, AngularTolerancePin.Id]);
        return static access => {
            access.GetTolerance(out double absolute, out double relative);
            access.GetTolerance(out Angle angular);
            return (absolute, relative, angular);
        };
    }

    public Func<IDataAccess, Language> Language() {
        SupportedPins.Add(LinguisticCulturePin.Id);
        return static access => {
            access.GetLanguage(out Language language);
            return language;
        };
    }

    // --- [SETTINGS]

    public Func<T> Setting<T>(GrasshopperIO.Name key, T fallback, Nomen nomen, Seq<T> choices = default) where T : notnull {
        Preference<T> preference = GrasshopperPreferences.Object(Owner, key, fallback, nomen);
        Func<T> read = () => Session.Run(() => preference.Read.RunSafe(), fallback);
        Seq<T> offered = choices.IsEmpty && typeof(T).IsEnum ? toSeq((T[])Enum.GetValues(typeof(T))) : choices;
        Rows = Rows.Add(() => read() switch {
            bool state => Some<BarItem>(new RadioToggle(icon: null, nomen, state, value => Written(preference, (T)(object)value))),
            var current when !offered.IsEmpty => Some<BarItem>(Choice(preference, current, nomen, offered)),
            var current => Typed(preference, current, nomen)
                || Session.Run(IO.fail<Option<BarItem>>(Fault.Of(RhinoReason.Declined, typeof(T))), None),
        });
        return read;
    }

    private static DropDown<T> Choice<T>(Preference<T> preference, T current, Nomen nomen, Seq<T> choices) where T : notnull {
        DropDown<T> choice = new(nomen, value => Written(preference, value));
        choices.Iter(item => choice.AddOption(item, new Nomen(string.Create(CultureInfo.InvariantCulture, $"{item}"), nomen.Info)));
        choice.SetValue(current);
        return choice;
    }

    private static Option<BarItem> Typed<T>(Preference<T> preference, T current, Nomen nomen) where T : notnull
        => Optional(TypeAssistantServer.Find<T>()).Filter(static assistant => assistant.ZupportsRoundTripping).Map(assistant => {
            Pear<T> existing = Garden.Pear(current);
            TextField field = new(icon: null, nomen, assistant.Format(current));
            field.TextChanged += (_, text) => {
                Result<T> parsed = assistant.Parse(constructor: null, text, existing);
                field.Validator = _ => parsed.Success;
                Conversions.Present(parsed.Success, parsed.Value).Iter(value => Written(preference, value));
            };
            return (BarItem)field;
        });

    private static Unit Written<T>(Preference<T> preference, T value) where T : notnull => Session.Run(preference.Write(value), unit);

    // --- [ATTRIBUTES]

    public Unit Body(Func<SizeF> minimum, Func<SizeF> maximum, Action<Context, Skin, Shade, RectangleF> paint, Option<IResponsive> widget = default)
        => Body(() => (minimum(), maximum()), paint, widget);

    private Unit Body(Func<(SizeF Minimum, SizeF Maximum)> limits, Action<Context, Skin, Shade, RectangleF> paint, Option<IResponsive> widget) {
        Owner.OverrideAttributes(new BodyAttributes(Owner, limits, paint, widget));
        return unit;
    }

    // --- [LIFECYCLE]

    public Unit Attached(IO<Unit> attached) {
        _attachments = _attachments.Add(attached);
        return unit;
    }
}
