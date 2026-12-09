using System.Collections.Generic;
using System.Globalization;
using System.Reflection;
using Eto.Drawing;
using Grasshopper2.Animation;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Parameters;
using Grasshopper2.Parsing;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Types.Linguistic;
using Grasshopper2.UI;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.InputPanel;
using Grasshopper2.UI.Skinning;
using Grasshopper2.UI.Toolbar;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Widgets;
using Rasm.Rhino;
using Rasm.Rhino.Persistence;
using Rasm.Rhino.Widgets;
using Rhino;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IComponentDefinition<TSelf> where TSelf : Component<TSelf>, IComponentDefinition<TSelf> {
    public static abstract Nomen DeclaredNomen { get; }

    public static abstract Func<IDataAccess, Fin<Unit>> Define(Ports<TSelf> ports);
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Modularity(string Category, Color Colour, bool Hidden);

internal sealed record PortSide(
    string VisibleKey, Seq<IParameter> Saved, Func<ModularList> Parameters, Action<IParameter, Requirement, Option<Modularity>> Add, Action<IParameter> Remove, Func<IParameter, int> IndexOf);

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class Component<TSelf> : ModularComponent, GrasshopperIO.ICustomIoId, IPinCushion, IAnimatableObject
    where TSelf : Component<TSelf>, IComponentDefinition<TSelf> {

    // --- [IDENTITY]

    private Option<(Ports<TSelf> Ports, Func<IDataAccess, Fin<Unit>> Solve)> _declared;

    protected Component()
        : base(TSelf.DeclaredNomen switch {
            { Chapter: var chapter } nomen when string.IsNullOrWhiteSpace(chapter) => nomen.WithChapter(typeof(TSelf).Assembly.GetCustomAttribute<AssemblyTitleAttribute>()?.Title),
            var nomen => nomen,
        }) { }

    protected Component(GrasshopperIO.IReader reader) : base(reader) {
        AddOutputs(new OutputAdder(this));
        _declared.Iter(held => held.Ports.Restore(reader));
    }

    public Guid CustomIoId => DataTypes.IoId(typeof(TSelf));

    public IEnumerable<Guid> SupportedPins => _declared.ToSeq().Bind(static held => toSeq(held.Ports.SupportedPins));

    // --- [TOPOLOGY]

    protected sealed override void AddInputs(ModularInputAdder inputs) => _declared = Declared();

    protected sealed override void AddOutputs(ModularOutputAdder outputs) { }

    public sealed override void VariableParameterMaintenance() => _declared = _declared || Some(Declared());

    private (Ports<TSelf> Ports, Func<IDataAccess, Fin<Unit>> Solve) Declared() =>
        new Ports<TSelf>((TSelf)this) switch {
            var ports => (ports, ports.Define()),
        };

    // --- [SOLUTION]

    protected sealed override void Process(IDataAccess access) => _declared.Iter(held => ignore(held.Solve(access).IfFail(error => Reported(access, error))));

    private static Unit Reported(IDataAccess access, Error error) {
        Seq<Error> leaves = toSeq(error.AsIterable()).Filter(static leaf => !leaf.Is(Errors.Cancelled)).Strict();
        leaves.Iter(leaf => access.AddError(leaf.Message, leaf.Inner.Map(static cause => cause.Message).ValueUnsafe()));
        return leaves.Filter(static leaf => leaf.IsExceptional).Iter(static leaf => Session.Run(IO.fail<Unit>(leaf), unit));
    }

    // --- [DISPLAY]

    private Seq<IWidgetDisplay> Widgets => _declared.ToSeq().Bind(static held => held.Ports.Widgets);

    public sealed override bool DisplayCapable => base.DisplayCapable || !Widgets.IsEmpty;

    public sealed override BoundingBox DisplayBounds() => Widgets.Fold(base.DisplayBounds(), static (box, widget) => BoundingBox.Union(box, widget.Bounds));

    protected sealed override void PopulateDisplay(SolutionData result, DisplayBag bag, CancellationToken token) {
        base.PopulateDisplay(result, bag, token);
        Widgets.Iter(widget => widget.Published(result, Optional(bag.Rules)));
    }

    // --- [ANIMATION]

    public bool CanAnimate => Widgets.Exists(static widget => widget.Animates);

    public long SuggestedFrameCount(IObjectState start, IObjectState end) =>
        (start, end) is (KnobState first, KnobState last)
            ? Session.Run(Knob.All(Widgets).Map(knobs => knobs.Choose(knob =>
                    from low in first.Values.Find(knob.At).Bind(knob.Number)
                    from high in last.Values.Find(knob.At).Bind(knob.Number)
                    select long.Abs(high.Tick - low.Tick) + 1L)
                .Max(0L)), 0L)
            : 0L;

    public IObjectState GetCurrentState(out IObjectState lowest, out IObjectState highest) {
        Seq<Knob> knobs = Session.Run(Knob.All(Widgets), []);
        (lowest, highest) = (
            KnobState.Of(knobs, static knob => knob.Measure.Range.Low > double.MinValue ? knob.Measure.Range.Low : knob.Value),
            KnobState.Of(knobs, static knob => knob.Measure.Range.High < double.MaxValue ? knob.Measure.Range.High : knob.Value));
        return KnobState.Of(knobs, static knob => knob.Value);
    }

    public IObjectState Animate(IObjectState start, IObjectState end, long currentFrame, long totalFrames) =>
        Session.Run(
            from posed in (start, end) is (KnobState first, KnobState last) ? Posed(first.Toward(last, totalFrames > 1 ? double.Clamp((double)currentFrame / (totalFrames - 1), 0d, 1d) : 0d)) : unitIO
            from knobs in Knob.All(Widgets)
            select (IObjectState)KnobState.Of(knobs, static knob => knob.Value),
            KnobState.Of([], static knob => knob.Value));

    private IO<Unit> Posed(HashMap<KnobAt, double> values) => Widgets.TraverseM(widget => widget.Posed(values)).As().Map(static _ => unit);

    // --- [PANELS]

    public override void AppendToInputPanel(InputPanel panel) {
        base.AppendToInputPanel(panel);
        Seq<BarItem> rows = _declared.ToSeq().Bind(static held => held.Ports.Rows).Choose(static row => row()).Strict();
        if (!rows.IsEmpty) {
            using IDisposable category = panel.BeginCategory(Nomen.Name);
            rows.Iter(row => panel.AddBar(drawCategoryLabels: false, row));
        }
    }
}

public sealed class Ports<TSelf> where TSelf : Component<TSelf>, IComponentDefinition<TSelf> {

    // --- [STATE]

    private const byte RoundTripDigits = 17;
    private readonly PortSide _inputs;
    private readonly PortSide _outputs;
    private Seq<IParameter> _restored;
    private Seq<Func<TSelf, IO<Unit>>> _attachments;
    private Option<EnvIO> _attachment;

    internal Ports(TSelf owner) {
        Owner = owner;
        ModularInputAdder input = new(new InputAdder(owner));
        ModularOutputAdder output = new(new OutputAdder(owner));
        _inputs = new PortSide(
            "InputVisibleList",
            toSeq(owner.Parameters.Inputs).Strict(),
            () => owner.ModularInputs,
            (parameter, requirement, modularity) => modularity.Match(
                Some: placed => {
                    if (placed.Hidden) input.AddHidden(parameter, placed.Category, placed.Colour, requirement);
                    else input.Add(parameter, placed.Category, placed.Colour, requirement);
                },
                None: () => input.RegularAdder.Add(parameter, requirement)),
            parameter => owner.Parameters.RemoveInput(parameter, undo: null),
            owner.Parameters.IndexOfInput);
        _outputs = new PortSide(
            "OutputVisibleList",
            toSeq(owner.Parameters.Outputs).Strict(),
            () => owner.ModularOutputs,
            (parameter, _, modularity) => modularity.Match(
                Some: placed => {
                    if (placed.Hidden) output.AddHidden(parameter, placed.Category, placed.Colour);
                    else output.Add(parameter, placed.Category, placed.Colour);
                },
                None: () => output.RegularAdder.Add(parameter)),
            parameter => owner.Parameters.RemoveOutput(parameter, undo: null),
            owner.Parameters.IndexOfOutput);
        _restored = _inputs.Saved + _outputs.Saved;
        owner.DocumentChanged += (_, args) => Reattached(Optional(args.NewDocument));
    }

    public TSelf Owner { get; }

    internal LanguageExt.HashSet<Guid> SupportedPins { get; private set; } = HashSet<Guid>();

    internal Seq<Func<Option<BarItem>>> Rows { get; private set; }

    // --- [TOPOLOGY]

    internal Func<IDataAccess, Fin<Unit>> Define() {
        Func<IDataAccess, Fin<Unit>> solve = TSelf.Define(this);
        Seq(_inputs, _outputs).Iter(side => _restored.Filter(orphan => side.IndexOf(orphan) >= 0).Strict().Iter(side.Remove));
        _restored = [];
        return solve;
    }

    internal Unit Restore(GrasshopperIO.IReader reader) =>
        Seq(_inputs, _outputs).Filter(side => reader.HasItem(side.VisibleKey)).Iter(side =>
            side.Saved.Zip(toSeq(reader.BooleanArray(side.VisibleKey))).Iter(saved => {
                ModularList parameters = side.Parameters();
                if (saved.Second) parameters.Show(parameters.IndexOf(saved.First));
                else parameters.Hide(parameters.IndexOf(saved.First));
            }));

    // --- [INPUTS]

    public Func<IDataAccess, Fin<T>> Item<T>(Parameter<T> parameter, Option<T> initial = default, Option<Modularity> modularity = default) where T : notnull =>
        Read(Input(parameter, Access.Item, Requirement.MustExist, initial, modularity), static (access, at) => Present(access, at, access.GetItem(at, out T item), item));

    public Func<IDataAccess, Fin<T>> Item<T>(Parameter parameter) where T : notnull =>
        Read(Bound(parameter, _inputs, Access.Item, Requirement.MustExist, static held => held, None), static (access, at) => Present(access, at, access.GetItem(at, out T item), item));

    public Func<IDataAccess, Fin<Pear<T>>> Pear<T>(Parameter<T> parameter, Option<T> initial = default, Option<Modularity> modularity = default) where T : notnull =>
        Read(Input(parameter, Access.Item, Requirement.MustExist, initial, modularity), static (access, at) => Present(access, at, access.GetPear(at, out Pear<T> pear), pear));

    public Func<IDataAccess, Fin<Option<T>>> Maybe<T>(Parameter<T> parameter, Option<T> initial = default, Option<Modularity> modularity = default) where T : notnull =>
        Read<Option<T>>(Input(parameter, Access.Item, Requirement.MayBeMissing, initial, modularity), static (access, at) => Conversions.Present(access.GetItem(at, out T item), item));

    public Func<IDataAccess, Fin<TEnum>> Choice<TEnum>(Parameter<int> parameter, TEnum initial, Option<Modularity> modularity = default) where TEnum : struct, Enum {
        Parameter<int> bound = Input(parameter, Access.Item, Requirement.MustExist, Some(Convert.ToInt32(initial, CultureInfo.InvariantCulture)), modularity);
        bound.Presets.AddEnum<TEnum>();
        return Read(bound, static (access, at) => Present(access, at, access.GetItem(at, out TEnum choice), choice));
    }

    public Func<IDataAccess, Fin<Twig<T>>> Twig<T>(Parameter<T> parameter, Option<Modularity> modularity = default) where T : notnull =>
        Read<Twig<T>>(Input(parameter, Access.Twig, parameter.Requirement, None, modularity), static (access, at) => access.GetTwig(at, out Twig<T> twig) ? twig : Garden.TwigEmpty<T>());

    public Func<IDataAccess, Fin<Tree<T>>> Tree<T>(Parameter<T> parameter, Option<Modularity> modularity = default) where T : notnull =>
        Read<Tree<T>>(Input(parameter, Access.Tree, parameter.Requirement, None, modularity), static (access, at) => access.GetTree(at, out Tree<T> tree) ? tree : Garden.TreeEmpty<T>());

    public Func<IDataAccess, Fin<Length>> Length(Parameter<double> parameter, Option<double> initial = default, Option<Modularity> modularity = default) {
        Func<IDataAccess, Fin<double>> read = Item(parameter, initial, modularity);
        Func<IDataAccess, double> scale = Units(UnitSystem.Meters);
        return access => read(access).Map(value => UnitsNet.Length.FromMeters(UnitsNet.QuantityValue.FromDoubleRounded(value / scale(access), RoundTripDigits)));
    }

    private Func<IDataAccess, Fin<TOut>> Read<TOut>(IParameter bound, Func<IDataAccess, int, Fin<TOut>> get) =>
        access => get(access, _inputs.IndexOf(bound));

    private Parameter<T> Input<T>(Parameter<T> declared, Access access, Requirement requirement, Option<T> initial, Option<Modularity> modularity) where T : notnull =>
        Bound(declared, _inputs, access, requirement, held => initial.Fold(held, static (seeded, value) => seeded.Set(value)), modularity.Filter(_ => requirement is Requirement.MayBeMissing || initial.IsSome));

    private static Fin<T> Present<T>(IDataAccess access, int at, bool present, T value) =>
        present ? value : Fault.Of(RhinoReason.Missing, access.NameIn(at));

    // --- [OUTPUTS]

    public Func<IDataAccess, T, Unit> Output<T>(Parameter<T> parameter, Option<Modularity> modularity = default) where T : notnull =>
        Write<T, T>(parameter, Access.Item, modularity, static (access, at, value) => access.SetItem(at, value));

    public Func<IDataAccess, Pear<T>, Unit> OutputPear<T>(Parameter<T> parameter, Option<Modularity> modularity = default) where T : notnull =>
        Write<T, Pear<T>>(parameter, Access.Item, modularity, static (access, at, pear) => access.SetPear(at, pear));

    public Func<IDataAccess, Seq<T>, Unit> Outputs<T>(Parameter<T> parameter, Option<Modularity> modularity = default) where T : notnull =>
        Write<T, Seq<T>>(parameter, Access.Twig, modularity, static (access, at, values) => access.SetTwig(at, values.ToArray()));

    public Func<IDataAccess, Tree<T>, Unit> OutputTree<T>(Parameter<T> parameter, Option<Modularity> modularity = default) where T : notnull =>
        Write<T, Tree<T>>(parameter, Access.Tree, modularity, static (access, at, tree) => access.SetTree(at, tree));

    public Func<IDataAccess, Length, Unit> OutputLength(Parameter<double> parameter, Option<Modularity> modularity = default) {
        Func<IDataAccess, double, Unit> write = Output(parameter, modularity);
        Func<IDataAccess, double> scale = Units(UnitSystem.Meters);
        return (access, length) => write(access, length.Meters.ToDouble() * scale(access));
    }

    private Func<IDataAccess, TValue, Unit> Write<T, TValue>(Parameter<T> declared, Access access, Option<Modularity> modularity, Action<IDataAccess, int, TValue> set) where T : notnull {
        Parameter<T> bound = Bound(declared, _outputs, access, declared.Requirement, static held => held, modularity);
        return fun((IDataAccess data, TValue value) => set(data, _outputs.IndexOf(bound), value));
    }

    // --- [BINDING]

    private TParameter Bound<TParameter>(TParameter declared, PortSide side, Access access, Requirement requirement, Func<TParameter, IParameter> seeded, Option<Modularity> modularity)
        where TParameter : AbstractParameter {
        Seq<TParameter> candidates = toSeq(_restored.OfType<TParameter>()).Filter(held => held.GetType() == declared.GetType() && side.IndexOf(held) >= 0).Strict();
        Option<TParameter> matched = candidates.Find(held => string.Equals(held.UserName, declared.UserName, StringComparison.Ordinal))
            || candidates.Find(held => string.Equals(held.Nomen.Name, declared.Nomen.Name, StringComparison.Ordinal));
        TParameter bound = matched.IfNone(() => {
            side.Add(seeded(declared), requirement, modularity);
            return declared;
        });
        _restored = _restored.Filter(held => !ReferenceEquals(held, bound)).Strict();
        bound.OverrideAccess(access, expire: false);
        bound.Requirement = requirement;
        return bound;
    }

    // --- [WIDGETS]

    internal Seq<IWidgetDisplay> Widgets { get; private set; }

    public WidgetInput<TState> WidgetInput<TState, T>(Parameter<T> parameter, Func<TState, T> get, Func<TState, T, Fin<TState>> set) where T : notnull =>
        WidgetInputs.Of(Bound(parameter, _inputs, Access.Tree, Requirement.MayBeMissing, static held => held, Some(new Modularity("Values", OpenColor.Gray6, Hidden: true))), get, set);

    public Func<IDataAccess, TState, Fin<TState>> Widget<TState>(
        Func<WidgetState<TState>, Widget> definition, Func<TState, WidgetPresence> presence, params Seq<WidgetInput<TState>> widgetInputs)
        where TState : notnull {
        WidgetInstances<TState> instances = new(Owner, Widgets.Count, definition, presence, widgetInputs, _inputs.IndexOf);
        Widgets = Widgets.Add(instances);
        Attached(_ => instances.Attached);
        ignore(GrasshopperIO.IO.RegisterRestorableType(typeof(KnobState)));
        return instances.Read;
    }

    public Unit Sliders() =>
        new WidgetSliders(IO.lift(() => Widgets).Bind(static widgets => Knob.All(widgets))) switch {
            var sliders => Body(
                () => new SizeF(StandardLayout.ParameterMinWidth, sliders.Height),
                () => new SizeF(StandardLayout.LargeObjectWidth, sliders.Height),
                (context, skin, _, box) => sliders.Paint(context, skin, box),
                Some<IResponsive>(sliders)),
        };

    // --- [CONTEXT]

    public Func<IDataAccess, double> Units(UnitSystem basis) {
        SupportedPins += HashSet(Grasshopper2.Parameters.Standard.UnitSystemPin.Id);
        return access => {
            access.GetUnitScaling(basis, out double scale);
            return scale;
        };
    }

    public Func<IDataAccess, (double Absolute, double Relative, Angle Angular)> Tolerance() {
        SupportedPins += HashSet(
            Grasshopper2.Parameters.Standard.AbsoluteTolerancePin.Id, Grasshopper2.Parameters.Standard.RelativeTolerancePin.Id, Grasshopper2.Parameters.Standard.AngularTolerancePin.Id);
        return static access => {
            access.GetTolerance(out double absolute, out double relative);
            access.GetTolerance(out Angle angular);
            return (absolute, relative, angular);
        };
    }

    public Func<IDataAccess, Language> Language() {
        SupportedPins += HashSet(Grasshopper2.Parameters.Standard.LinguisticCulturePin.Id);
        return static access => {
            access.GetLanguage(out Language language);
            return language;
        };
    }

    // --- [SETTINGS]

    public Func<T> Setting<T>(GrasshopperIO.Name key, T fallback, Nomen nomen, Seq<T> choices = default) where T : notnull {
        Preference<T> preference = GrasshopperPreferences.Object(Owner, key, fallback, nomen);
        Rows = Rows.Add(() => Row(preference, fallback, nomen, choices));
        return () => Session.Run(preference.Read, fallback);
    }

    private static Option<BarItem> Row<T>(Preference<T> preference, T fallback, Nomen nomen, Seq<T> choices) where T : notnull =>
        (Session.Run(preference.Read, fallback), choices.IsEmpty && typeof(T).IsEnum ? toSeq(Enum.GetValues(typeof(T)).Cast<T>()) : choices) switch {
            (bool state, _) => Some<BarItem>(new RadioToggle(icon: null, nomen, state, value => Written(preference, (T)(object)value))),
            (var current, { IsEmpty: false } offered) => Some<BarItem>(Choice(preference, current, nomen, offered)),
            (var current, _) => Typed(preference, current, nomen)
                || Session.Run(IO.fail<Option<BarItem>>(Fault.Of(RhinoReason.Declined, typeof(T).ToString())), None),
        };

    private static DropDown<T> Choice<T>(Preference<T> preference, T current, Nomen nomen, Seq<T> choices) where T : notnull {
        DropDown<T> choice = new(nomen, value => Written(preference, value));
        choices.Iter(item => choice.AddOption(item, new Nomen(string.Create(CultureInfo.InvariantCulture, $"{item}"), nomen.Info)));
        choice.SetValue(current);
        return choice;
    }

    private static Option<BarItem> Typed<T>(Preference<T> preference, T current, Nomen nomen) where T : notnull =>
        Optional(TypeAssistantServer.Find<T>()).Filter(static assistant => assistant.ZupportsRoundTripping).Map(assistant => {
            Pear<T> existing = Garden.Pear(current);
            string initial = assistant.Format(current);
            Result<T> parsed = Result<T>.Succeed(current, initial);
            TextField field = new(icon: null, nomen, initial) { Validator = _ => parsed.Success };
            field.TextChanged += (_, text) => {
                parsed = assistant.Parse(constructor: null, text, existing);
                if (parsed.Success) Written(preference, parsed.Value);
            };
            return (BarItem)field;
        });

    private static Unit Written<T>(Preference<T> preference, T value) where T : notnull => Session.Run(preference.Write(value), unit);

    // --- [ATTRIBUTES]

    public Unit Body(Func<SizeF> minimum, Func<SizeF> maximum, Action<Context, Skin, Shade, RectangleF> paint, Option<IResponsive> widget = default) {
        Owner.OverrideAttributes(new BodyAttributes(Owner, minimum, maximum, paint, widget));
        return unit;
    }

    // --- [LIFECYCLE]

    public Unit Attached(Func<TSelf, IO<Unit>> acquire) {
        _attachments = _attachments.Add(acquire);
        return unit;
    }

    private Unit Reattached(Option<Document> document) {
        _attachment.Iter(static scope => scope.Dispose());
        _attachment = _attachments.IsEmpty ? None : document.Map(static _ => EnvIO.New(token: CancellationToken.None));
        return _attachment.Iter(scope => Session.Run(IO.liftVAsync(_ => _attachments.TraverseM(acquire => acquire(Owner)).As().Map(static _ => unit).RunAsync(scope)), unit));
    }
}
