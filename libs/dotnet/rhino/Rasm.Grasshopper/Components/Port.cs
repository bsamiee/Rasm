using System.Collections.Generic;
using System.Globalization;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Types.Colour;
using Grasshopper2.UI;
using Grasshopper2.UI.Toolbar;
using GrasshopperIO;
using Rasm.Editing.Properties;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Components;

// --- [TYPES] ---------------------------------------------------------------------------

public delegate void HostCheck<T>(IDataAccess access, ref T value, string name);

public abstract record Port {
    public required Name Key { get; init; }
    public required Nomen Nomen { get; init; }
    public string Code { get => SuppliedCode.IfNone(() => Prefix.IfNone(Key.ToString)); init => SuppliedCode = value; }
    internal Option<string> SuppliedCode { get; private init; }
    internal Option<string> Prefix { get; init; }
    public required Access Access { get; init; }
    public required Requirement Requirement { get => Access is Access.Item && HasDefault ? Requirement.MayBeMissing : field; init; }
    public required PortCodec Codec { get; init; }
    public AccessVariability Variability { get; init; } = AccessVariability.None;
    public Placement Placement { get; init; } = new Placement.Wired();
    public Modifiers Modifiers { get; init; } = Modifiers.Empty;
    public Option<string> Expression { get; init; }
    public Option<Colour> Colour { get; init; }
    public MetaData HardMeta { get; init; } = MetaData.Empty;
    public MetaData SoftMeta { get; init; } = MetaData.Empty;
    public Seq<Name> Formerly { get; init; }
    public Seq<Action<IDocumentObject>> Settings { get; init; }

    internal Seq<Seq<(Type Owner, string Member)>> MemberPaths { get; init; }
    internal Seq<Seq<(Name Chooser, int Index)>> Cases { get; init; }
    internal bool CaseVisibility { get; init; }
    internal bool Shared { get; init; }

    internal Name Origin { get => field == Name.Empty ? Key : field; init; } = Name.Empty;

    internal Seq<Guid> Pins
        => Placement switch {
            Placement.Pinned { Pin: var pin } => [pin],
            Placement.Panel => [],
            Placement.Wired or Placement.Optional or Placement.Repeated or Placement.Viewport => Codec.Pins,
        };

    public abstract Type ValueType { get; }
    internal abstract bool HasDefault { get; }
    internal abstract string Explained { get; }
    internal bool IsSettled => HasDefault || Placement is Placement.Pinned;

    public static Port<T> Of<T>(Side side, Name key, Access access = Access.Item, PortCodec<T>? codec = null) where T : notnull
        => new Slot(key, StateShape.Worded(key.Label)).Leaf<T>(access, (side, access) is (Side.Input, Access.Item) ? Requirement.MustExist : Requirement.MayBeMissing,
            codec ?? PortCodec.For<T>(side).IfNone(static () => new PortCodec<T>()));

    public static Port<T> Panel<T>(Name key, T initial, string category = "") where T : notnull
        => Of<T>(Side.Input, key) with { Default = Some(initial), Placement = new Placement.Panel(category) };

    public static Option<UiNumber> Bounds<T>(double low, double high, Option<T> current = default, Option<int> decimals = default) where T : notnull
        => Conversions.Present(double.IsFinite(low) && double.IsFinite(high) && high > low,
                (Low: decimal.CreateSaturating(low), High: decimal.CreateSaturating(high)))
            .Filter(static limits => limits.Low > decimal.MinValue && limits.High < decimal.MaxValue && limits.High > limits.Low)
            .Map(limits => {
                int precision = int.Clamp(decimals.IfNone(ShapeArchive.IsIntegral(typeof(T)) ? 0 : 2), UiNumber.MinDecimals, UiNumber.MaxDecimals);
                decimal start = current.Bind(Domain.Number).Filter(double.IsFinite).Map(decimal.CreateSaturating).IfNone(limits.Low);
                return UiNumber.Standard(limits.Low, limits.High, start, precision);
            });

    internal abstract Port RepeatedItem(int index);

    internal abstract Fin<object?> Read(Solving at);

    internal Fin<bool> Arrives(Solving at)
        => Placement switch {
            Placement.Panel or Placement.Pinned => false,
            Placement.Repeated => at.Layout.Repeated(Key).Exists(index => Holds(at.Access, index)),
            Placement.Wired or Placement.Optional or Placement.Viewport => at.Layout.Located(this, Side.Input).Map(index => Holds(at.Access, index)),
        };

    private static bool Holds(IDataAccess access, int index)
        => IterationInputs.Held(access, index) is IPear or ITwig { LeafCount: > 0 } or ITree { LeafCount: > 0 };

    internal abstract Fin<object?> Setting(Component owner, Solving? at = null);

    internal abstract Fin<DocumentEdit> Stored(Component owner, object? value);

    internal abstract Option<BarControl> Row(IDocumentObject owner);

    internal static DropDown<T> Listed<T>(Nomen nomen, IEnumerable<Preset<T>> presets, Option<T> current) {
        DropDown<T> choice = new(nomen);
        _ = toSeq(presets).Iter(preset => choice.AddOption(preset.Value, new Nomen(Conversions.Present(preset.Info).IfNone(preset.Name), nomen.Info)));
        _ = current.Iter(value => ignore(choice.SetValue(value)));
        return choice;
    }

    internal bool Reaches(Type owner, Seq<string> chain)
        => !chain.IsEmpty && MemberPaths.Exists(path => path.Count - chain.Count is >= 0 and var start
            && owner.IsAssignableFrom(path[start].Owner)
            && path.Skip(start).Map(static step => step.Member).SequenceEqual(chain, StringComparer.Ordinal));
}

public sealed record Port<T> : Port where T : notnull {
    public Option<T> Default { get; init; }
    public Option<Tree<T>> Initial { get; init; }
    public Option<UiNumber> Hint { get; init; }
    public Seq<Rule<T>> Rules { get; init; }
    internal Option<T> WhenEmpty { get; init; }

    public override Type ValueType => typeof(T);
    internal override bool HasDefault => Default.IsSome;

    internal override string Explained
        => Codec.Explained(string.Join(Environment.NewLine, Conversions.Present(Nomen.Info).ToSeq() + (Default || WhenEmpty).Map(static value => $"{DerivedDefaults<T>.Named(value)} when empty.").ToSeq()));

    internal StoredValueKey<T> Saved => new(Key.ToString()) {
        Form = TypeDefinition.Declared<T>().Map(static type => type.Storage).IfNone(StoredForm.Of<T>),
        Formerly = Formerly.Map(static name => name.ToString()).Strict(),
    };

    internal override Port RepeatedItem(int index)
        => this with {
            Key = Key.WithIndex(index),
            Code = string.Create(CultureInfo.InvariantCulture, $"{Code}{index + 1}"),
            Access = Access.Item,
            Initial = Initial.Filter(tree => tree.AllTwigs.Any(twig => index < twig.LeafCount))
                .Map(tree => Garden.TreeFromTwigs(tree.Paths, tree.AllTwigs.Select(twig => index < twig.LeafCount
                    ? Garden.TwigFromOneValue(pear: twig[index])
                    : Garden.TwigEmpty<T>()))),
        };

    // --- [DATA]

    internal override Fin<object?> Setting(Component owner, Solving? at = null)
        => (Placement switch {
            Placement.Pinned { Pin: var pin } => (at?.Pinned<T>(pin) ?? Solving.Pinned<T>(owner, pin)) || Default,
            Placement.Panel => Default.Map(fallback => owner.Held(Saved, fallback)),
            Placement.Wired or Placement.Optional or Placement.Repeated or Placement.Viewport => Default,
        })
            .ToFin(Fault.Of(RhinoReason.Missing, Key)).Map(static object? (value) => Garden.Pear(value));

    internal override Fin<DocumentEdit> Stored(Component owner, object? value)
        => Conversions.Cast<T>(value is Pear<T> pear ? pear.Item : value, Key).Bind(Entered)
            .Bind(held => DocumentEdit.SetValue(owner, Saved, held));

    private Fin<T> Entered(T value) => Rules.FoldM(value, (held, rule) => rule.Entered(held, Key)).As();

    internal override Fin<object?> Read(Solving at)
        => (Placement switch {
            Placement.Panel or Placement.Pinned => Setting(at.Owner, at),
            Placement.Repeated => at.Layout.Repeated(Key)
                .Traverse(index => Read(at, index, Access.Item).Bind(held => held switch {
                    Pear<T> pear => Fin.Succ<Pear<T>?>(pear),
                    null => Default.Map(static value => Garden.Pear(value)).ValueUnsafe(),
                    _ => Fault.Of(RhinoReason.Mismatched, (Key, index)),
                }))
                .As().Map(static object? (pears) => Garden.TwigFromPears(pears)),
            Placement.Wired or Placement.Optional or Placement.Viewport => at.Layout.Located(this, Side.Input).Bind(index => Read(at, index, Access)),
        }).Bind(value => Checked(at, value ?? Default.Map(static object (item) => Garden.Pear(item)).ValueUnsafe())).Bind(value => (Placement, value) switch {
            (Placement.Viewport, Pear<T> pear) => at.Widgets.Find(Key.ToString()).ToFin(Fault.Of(RhinoReason.Missing, Key))
                .Bind(instances => Conversions.Cast<WidgetInstances<T>>(instances, Key))
                .Bind(instances => instances.Read(at, pear))
                .Map(object? (held) => pear.WithItem(held)),
            (Placement.Wired or Placement.Optional or Placement.Panel or Placement.Pinned or Placement.Repeated or Placement.Viewport, _) => Fin.Succ(value),
        });

    private Fin<object?> Read(Solving at, int index, Access target)
        => (at.Access.AccessIn(index), target) switch {
            (Access.Item or Access.Twig, Access.Tree) when Shared => Fault.Of(RhinoReason.Mismatched, (Key, Access)),
            (Access.Twig or Access.Tree, Access.Item) or (Access.Tree, Access.Twig) => Fault.Of(RhinoReason.Mismatched, (at.Access.NameIn(index), at.Access.AccessIn(index), target)),
            _ => Codec.Unpacked(IterationInputs.Held(at.Access, index), at).Bind(Fin<object?> (value) => (target, value) switch {
                (Access.Item, null) when !HasDefault && Requirement is not (Requirement.MayBeNull or Requirement.MayBeMissing) => Fault.Of(RhinoReason.Missing, at.Access.NameIn(index)),
                (Access.Twig, null) => Garden.TwigEmpty<T>(),
                (Access.Twig, Pear<T> pear) => Garden.TwigFromOneValue(pear: pear),
                (Access.Tree, null) => Garden.TreeEmpty<T>(),
                (Access.Tree, Pear<T> pear) => Garden.TreeFromPears([pear]),
                (Access.Tree, Twig<T> twig) => Garden.TreeFromTwigs([twig]),
                _ => Fin.Succ(value),
            }),
        };

    private Fin<object?> Checked(Solving at, object? value) {
        Fin<Pear<T>> Apply(Pear<T> pear) => pear.WithItem(Rules.Fold(pear.Item, (held, rule) => rule.Applied(at.Access, held, Nomen.Name)));
        return (Rules.IsEmpty, value) switch {
            (false, Pear<T> pear) => Apply(pear).Map(static object? (held) => held),
            (false, Twig<T> twig) => twig.MapPears((_, pear) => Apply(pear), at.Token).Map(static object? (held) => held),
            (false, Tree<T> tree) => tree.MapPears((_, pear) => Apply(pear), at.Token).Map(static object? (held) => held),
            _ => value,
        };
    }

    // --- [CONTROLS]

    internal override Option<BarControl> Row(IDocumentObject owner) => Placement is Placement.Panel ? Default.Bind(fallback => Faced(owner, fallback)) : None;

    private Option<BarControl> Faced(IDocumentObject owner, T fallback) {
        T Read() => owner.Held(Saved, fallback);
        Fin<T> Write(T value, Guid gesture) => from entered in Entered(value)
                                               from stored in Session.Run(owner.Revise(Saved, fallback, _ => Fin.Succ(entered), ("Set", Nomen.Name), gesture))
                                               select entered;
        T Changed(Fin<T> offered, Guid gesture) => offered.Bind(value => Write(value, gesture)).IfFail(error => Session.Failed(error).Return(Read()));
        Seq<Preset<T>> presets = Codec is PortCodec<T> { Presets.IsEmpty: false } typed
            ? typed.Presets
            : TypeDefinition.Declared<T>().Map(static defined => defined.Presets).IfNone(DerivedDefaults<T>.Presets);
        return (Read() switch {
            bool state => Some<BarItem>(Toggled(value => (bool)(object)Changed((T)(object)value, Guid.NewGuid()), state)),
            var current when !presets.IsEmpty => Some<BarItem>(Chosen(value => Changed(value, Guid.NewGuid()), current, presets)),
            _ => None,
        }).Map(Barred)
            || Slid(Read, Changed)
            || Typed(Read, value => Write(value, Guid.NewGuid())).Map(Barred);
    }

    private static BarControl Barred(BarItem row) => new(new Bar(row) { Style = BarStyle.Default.WithoutCategories() });

    private static Action<TShown> Answering<TShown>(TShown current, Func<TShown, TShown> accept, Action<TShown> show) where TShown : notnull {
        Lock changing = new();
        return offered => {
            lock (changing) {
                TShown prior = current;
                _ = Conversions.Present(!EqualityComparer<TShown>.Default.Equals(prior, offered), offered).Map(accept)
                    .Iter(accepted => show(current = EqualityComparer<TShown>.Default.Equals(current, prior) ? accepted : current));
            }
        };
    }

    private RadioToggle Toggled(Func<bool, bool> write, bool current) {
        RadioToggle toggle = new(icon: null, Nomen, current);
        Action<bool> answer = Answering(current, write, toggle.SetState);
        toggle.StateChanged += (_, offered) => answer(offered);
        return toggle;
    }

    private DropDown<T> Chosen(Func<T, T> write, T current, Seq<Preset<T>> presets) {
        DropDown<T> choice = Listed(Nomen, presets, Some(current));
        Action<T> answer = Answering(current, write, value => ignore(choice.SetValue(value)));
        choice.ValueChanged += (_, offered) => answer(offered);
        return choice;
    }

    private Option<BarControl> Slid(Func<T> read, Func<Fin<T>, Guid, T> write)
        => from limits in Hint.Filter(static limits => limits.HasLowerLimit && limits.HasUpperLimit)
           from initial in DerivedDefaults<T>.Stepped(limits, read())
           select fun(() => {
               Option<Guid> gesture = None;
               NumberSlider slider = new(Nomen, limits.WithValue(initial));
               BarControl control = Barred(slider);
               control.MouseDown += (_, args) => gesture = args.Buttons is MouseButtons.Primary ? Some(Guid.NewGuid()) : None;
               control.MouseUp += (_, _) => gesture = None;
               control.LostFocus += (_, _) => gesture = None;
               Action<decimal> answer = Answering(initial, offered => DerivedDefaults<T>.Stepped(limits,
                   write(DerivedDefaults<T>.Numbered(Some(read()), offered), gesture.IfNone(Guid.NewGuid))).IfNone(initial), slider.Slider.Values.Assign);
               slider.StateChanged += (_, offered) => answer(offered);
               return control;
           })();

    private Option<BarItem> Typed(Func<T> read, Func<T, Fin<T>> write) {
        TypeAssistantServer.FindOrMake(out ITypeAssistant<T> editor);
        return Optional(editor).Filter(static assistant => assistant.ZupportsRoundTripping).Map(assistant => {
            Atom<T> shown = Atom(read());
            TextField field = new(icon: null, Nomen.WithInfo(string.Join(Environment.NewLine, Conversions.Present(Nomen.Info).ToSeq().Add("Press Enter to apply."))), assistant.Format(shown.Value));
            Fin<T> Parsed() => ParameterValue.Parse(assistant, field.Text.Text, Garden.Pear(shown.Value)).Map(static pear => pear.Item);
            Option<string> Show(T value) => fun(() => field.SetText(assistant.Format(shown.Swap(_ => value))))().Return(Option<string>.None);
            void Report(Fin<Option<string>> notice) => notice.IfFail(static error => Some(error.Message)).Match(
                Some: text => field.SetSquiggle(MessageLevel.Warning, Nomen.Name, text),
                None: field.ClearSquiggle);

            field.TextChanged += (_, _) => Report(
                from value in Parsed()
                from accepted in Entered(value)
                select assistant.Same(value, accepted) ? None : Some($"Value will be set to {assistant.Format(accepted)}."));
            field.EnterPressed = () => Report(
                from value in Parsed()
                from unchanged in Fault.Unless(assistant.Same(shown.Value, read()), RhinoReason.Declined, Key)
                from accepted in write(value)
                select Show(accepted));
            field.EscapePressed = () => Report(Show(read()));
            return (BarItem)field;
        });
    }
}

public closed record Placement {
    public sealed record Wired : Placement;

    public sealed record Optional(string Category) : Placement {
        public Option<Color> Colour { get; init; }
        public Option<string> Icon { get; init; }
        public bool Hidden { get; init; } = true;
    }

    public sealed record Panel(string Category) : Placement;
    public sealed record Pinned(Guid Pin) : Placement;
    public sealed record Repeated(int Minimum = 1, int Maximum = int.MaxValue) : Placement;
    public sealed record Viewport(ViewportWidget Widget) : Placement;
}

public closed record Rule<T> where T : notnull {
    public sealed record Verify(Func<T, bool> Holds, string Text, string Details = "") : Rule<T>;
    public sealed record Rectify(Func<T, bool> Holds, Func<T, T> Repair, string Text, string Details = "") : Rule<T>;
    public sealed record Host(HostCheck<T> Check) : Rule<T>;

    internal Fin<T> Entered(T value, Name key)
        => this switch {
            Verify rule when !rule.Holds(value) => Fault.Of(RhinoReason.Invalid, key, inner: Error.New(
                rule.Details.Length is 0 ? rule.Text : string.Join(Environment.NewLine, rule.Text, rule.Details))),
            Rectify rule when !rule.Holds(value) => rule.Repair(value),
            Verify or Rectify or Host => value,
        };

    internal T Applied(IDataAccess access, T value, string name) {
        T held = value;
        return (this switch {
            Verify { Holds: var holds, Text: var text, Details: var details } => fun(() => access.Verify(held, holds, text, details))(),
            Rectify { Holds: var holds, Repair: var repair, Text: var text, Details: var details } => fun(() => access.Rectify(ref held, holds, repair, text, details))(),
            Host { Check: var check } => fun(() => check(access, ref held, name))(),
        }).Return(held);
    }
}
