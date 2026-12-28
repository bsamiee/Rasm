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
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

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
    public required Wire Wire { get; init; }
    public abstract Type ValueType { get; }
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

    public static Port<T> Of<T>(Side side, Name key, Access access = Access.Item, Wire<T>? wire = null) where T : notnull
        => new Slot(key, StateShape.Worded(key.Label)).Leaf<T>(access, (side, access) is (Side.Input, Access.Item) ? Requirement.MustExist : Requirement.MayBeMissing,
            wire ?? Wire.For<T>(side).IfNone(static () => new Wire<T>()));

    public static Port<T> Panel<T>(Name key, T initial, string category = "") where T : notnull
        => Of<T>(Side.Input, key) with { Default = Some(initial), Placement = new Placement.Panel(category) };

    internal Seq<Guid> Pins
        => Placement switch {
            Placement.Pinned { Pin: var pin } => [pin],
            Placement.Panel => [],
            Placement.Wired or Placement.Optional or Placement.Repeated or Placement.Viewport => Wire.Pins,
        };

    internal abstract bool HasDefault { get; }

    internal abstract string Explained { get; }

    internal bool IsSettled => HasDefault || Placement is Placement.Pinned;

    internal abstract Port RepeatedItem(int index);

    internal abstract Fin<object?> Read(Solving at);

    internal Fin<bool> Arrives(Solving at)
        => Placement switch {
            Placement.Panel or Placement.Pinned => false,
            Placement.Repeated => at.Layout.Repeated(Key).Exists(index => Holds(at.Access, index)),
            Placement.Wired or Placement.Optional or Placement.Viewport => at.Layout.Located(this, Side.Input).Map(index => Holds(at.Access, index)),
        };

    private static bool Holds(IDataAccess access, int index)
        => access.AccessIn(index) switch {
            Access.Item => access.GetIPear(index, out IPear pear) && pear is not null,
            Access.Twig => access.GetITwig(index, out ITwig twig) && twig is { LeafCount: > 0 },
            Access.Tree => access.GetITree(index, out ITree tree) && tree is { LeafCount: > 0 },
        };

    internal abstract Fin<object?> Setting(Component owner, Solving? at = null);

    internal abstract Fin<DocumentEdit> Stored(Component owner, object? value);

    internal abstract Option<BarControl> Row(IDocumentObject owner);

    internal bool Reaches(Type owner, Seq<string> chain)
        => !chain.IsEmpty && MemberPaths.Exists(path => path.Count - chain.Count is >= 0 and var start
            && owner.IsAssignableFrom(path[start].Owner)
            && path.Skip(start).Map(static step => step.Member).SequenceEqual(chain, StringComparer.Ordinal));

    public static Option<UiNumber> Bounds<T>(double low, double high, Option<T> current = default, Option<int> decimals = default) where T : notnull
        => Conversions.Present(double.IsFinite(low) && double.IsFinite(high) && high > low,
                (Low: decimal.CreateSaturating(low), High: decimal.CreateSaturating(high)))
            .Filter(static limits => limits.Low > decimal.MinValue && limits.High < decimal.MaxValue && limits.High > limits.Low)
            .Map(limits => {
                bool integral = Type.GetTypeCode(ShapeArchive.Keyed(typeof(T)).Map(static keyed => keyed.Shape.Type).IfNone(typeof(T)))
                    is >= TypeCode.SByte and <= TypeCode.UInt64;
                int precision = int.Clamp(decimals.IfNone(integral ? 0 : 2), UiNumber.MinDecimals, UiNumber.MaxDecimals);
                decimal start = current.Bind(Domain.Number).Filter(double.IsFinite).Map(decimal.CreateSaturating).IfNone(limits.Low);
                return UiNumber.Standard(limits.Low, limits.High, start, precision);
            });
}

public sealed record Port<T> : Port where T : notnull {
    public Option<T> Default { get; init; }
    public Option<Tree<T>> Initial { get; init; }
    public Option<UiNumber> Hint { get; init; }
    public Seq<Rule<T>> Rules { get; init; }
    public override Type ValueType => typeof(T);

    internal Option<T> WhenEmpty { get; init; }

    internal override bool HasDefault => Default.IsSome;

    internal override string Explained
        => Wire.Explained(string.Join(Environment.NewLine, Conversions.Present(Nomen.Info).ToSeq() + (Default || WhenEmpty).Map(static value => $"{DerivedDefaults<T>.Named(value)} when empty.").ToSeq()));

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

    internal StoredValueKey<T> Saved => new(Key.ToString()) {
        Form = TypeDefinition.Declared<T>().Map(static type => type.Storage).IfNone(StoredForm.Of<T>),
        Formerly = Formerly.Map(static name => name.ToString()).Strict(),
    };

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
                .Traverse(index => Wire.Read(at, index, this, Access.Item).Bind(held => held switch {
                    Pear<T> pear => Fin.Succ<Pear<T>?>(pear),
                    null => Default.Map(static value => Garden.Pear(value)).ValueUnsafe(),
                    _ => Fault.Of(RhinoReason.Mismatched, (Key, index)),
                }))
                .As().Map(static object? (pears) => Garden.TwigFromPears(pears)),
            Placement.Wired or Placement.Optional or Placement.Viewport => at.Layout.Located(this, Side.Input).Bind(index => Wire.Read(at, index, this)),
        }).Bind(value => Checked(at, value ?? Default.Map(static object (item) => Garden.Pear(item)).ValueUnsafe())).Bind(value => (Placement, value) switch {
            (Placement.Viewport, Pear<T> pear) => at.Widgets.Find(Key.ToString()).ToFin(Fault.Of(RhinoReason.Missing, Key))
                .Bind(instances => Conversions.Cast<WidgetInstances<T>>(instances, Key))
                .Bind(instances => instances.Read(at, pear))
                .Map(object? (held) => pear.WithItem(held)),
            (Placement.Wired or Placement.Optional or Placement.Panel or Placement.Pinned or Placement.Repeated or Placement.Viewport, _) => Fin.Succ(value),
        });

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

    internal override Option<BarControl> Row(IDocumentObject owner)
        => Placement is Placement.Panel
            ? Default.Map(fallback => owner.Held(Saved, fallback)).Bind(current => Faced(owner, current))
            : None;

    private Option<BarControl> Faced(IDocumentObject owner, T current) {
        Fin<T> Read() => Try.lift(() => owner.Held(Saved, Default.IfNone(current))).Run();
        Fin<T> Write(T value, Func<T, bool> matches, Guid gesture) => from latest in Read()
                                                                      from unchanged in Fault.Unless(matches(latest), RhinoReason.Declined, Key)
                                                                      from checkedValue in Entered(value)
                                                                      from stored in Session.Run(owner.Revise(Saved, latest, _ => Fin.Succ(checkedValue), ("Set", Nomen.Name), gesture))
                                                                      select checkedValue;
        T Changed(T value, Guid gesture) => Write(value, static _ => true, gesture).IfFail(error => Session.Failed(error).Return(Read().IfFail(current)));
        Seq<Preset<T>> presets = Wire is Wire<T> { Presets.IsEmpty: false } typed
            ? typed.Presets
            : TypeDefinition.Declared<T>().Map(static defined => defined.Presets).IfNone(DerivedDefaults<T>.Presets);
        return (current switch {
            bool state => Some<BarItem>(Toggled(value => (bool)(object)Changed((T)(object)value, Guid.NewGuid()), state)),
            _ when !presets.IsEmpty => Some<BarItem>(Chosen(value => Changed(value, Guid.NewGuid()), current, presets)),
            _ => None,
        }).Map(Barred)
            || Slid(Read, Changed, current)
            || Typed(Read, (value, matches) => Write(value, matches, Guid.NewGuid()), current).Map(Barred);
    }

    private static BarControl Barred(BarItem row) => new(new Bar(row) { Style = BarStyle.Default.WithoutCategories() });

    private RadioToggle Toggled(Func<bool, bool> write, bool current) {
        Atom<bool> shown = Atom(current);
        RadioToggle toggle = new(icon: null, Nomen, current);
        toggle.StateChanged += (_, offered) => _ = shown.Value == offered
            ? unit
            : fun(() => {
                bool accepted = write(offered);
                _ = shown.Swap(_ => accepted);
                toggle.SetState(accepted);
            })();
        return toggle;
    }

    private DropDown<T> Chosen(Func<T, T> write, T current, Seq<Preset<T>> presets) {
        DropDown<T> choice = new(Nomen);
        presets.Iter(preset => choice.AddOption(preset.Value, new Nomen(Conversions.Present(preset.Info).IfNone(preset.Name), Nomen.Info)));
        choice.SetValue(current);
        choice.ValueChanged += (_, offered) => ignore(choice.SetValue(write(offered)));
        return choice;
    }

    private Option<BarControl> Slid(Func<Fin<T>> read, Func<T, Guid, T> write, T current) {
        Option<UiNumber> bounds = Hint.Filter(static limits => limits.HasLowerLimit && limits.HasUpperLimit);
        return from limits in bounds
               from number in Domain.Number(current).Filter(double.IsFinite)
               let initial = limits.WithValue(decimal.CreateSaturating(number))
               select fun(() => {
                   Option<Guid> gesture = None;
                   Atom<decimal> shown = Atom(initial.Value);
                   NumberSlider slider = new(Nomen, initial);
                   BarControl control = Barred(slider);
                   control.MouseDown += (_, args) => gesture = args.Buttons is MouseButtons.Primary ? Some(Guid.NewGuid()) : None;
                   control.MouseUp += (_, _) => gesture = None;
                   control.LostFocus += (_, _) => gesture = None;
                   slider.StateChanged += (_, offered) => _ = shown.Value == offered
                       ? unit
                       : fun(() => {
                           T accepted = Accepted(read, write, offered, gesture, current);
                           decimal display = Domain.Number(accepted)
                               .Filter(double.IsFinite)
                               .Map(value => limits.WithValue(decimal.CreateSaturating(value)).Value)
                               .IfNone(initial.Value);
                           _ = shown.Swap(_ => display);
                           slider.Slider.Values.Assign(display);
                       })();
                   return control;
               })();
    }

    private static T Accepted(Func<Fin<T>> read, Func<T, Guid, T> write, decimal offered, Option<Guid> gesture, T current)
        => read().Bind(prior => Domain.Numbered(Some(prior), (double)offered).IfNone(() => Fault.Of(RhinoReason.OutOfRange, offered)))
            .Match(
                Succ: next => write(next, gesture.IfNone(Guid.NewGuid)),
                Fail: error => Session.Failed(error).Return(read().IfFail(current)));

    private Option<BarItem> Typed(Func<Fin<T>> read, Func<T, Func<T, bool>, Fin<T>> write, T current) {
        TypeAssistantServer.FindOrMake(out ITypeAssistant<T> editor);
        return Optional(editor).Filter(static assistant => assistant.ZupportsRoundTripping).Map(assistant => {
            Atom<T> shown = Atom(current);
            TextField field = new(icon: null,
                Nomen.WithInfo(Conversions.Present(Nomen.Info)
                    .Map(static text => string.Join(Environment.NewLine, text, "Press Enter to apply."))
                    .IfNone("Press Enter to apply.")),
                assistant.Format(current));
            Fin<Pear<T>> Parse(string text) => ParameterValue.Parse(assistant, text, Garden.Pear(shown.Value));
            Unit Report<TValue>(Fin<TValue> outcome, Action<TValue> accept) => outcome.Match(
                Succ: value => fun(() => { field.ClearSquiggle(); accept(value); })(),
                Fail: error => fun(() => field.SetSquiggle(MessageLevel.Warning, Nomen.Name, error.Message))());
            void Display(T value) {
                _ = shown.Swap(_ => value);
                field.SetText(assistant.Format(value));
            }

            field.TextChanged += (_, text) => ignore(Report(
                from pear in Parse(text)
                from accepted in Entered(pear.Item)
                select (Offered: pear.Item, Accepted: accepted),
                outcome => ignore(assistant.Same(outcome.Offered, outcome.Accepted)
                    ? unit
                    : fun(() => field.SetSquiggle(MessageLevel.Warning, Nomen.Name, $"Value will be set to {assistant.Format(outcome.Accepted)}."))())));
            field.EnterPressed = () => _ = Report(Parse(field.Text.Text)
                .Bind(pear => write(pear.Item, latest => assistant.Same(shown.Value, latest))), Display);
            field.EscapePressed = () => _ = Report(read(), Display);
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
