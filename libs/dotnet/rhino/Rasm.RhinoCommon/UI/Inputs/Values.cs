using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using Eto.Drawing;
using NodaTime;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.UI.Numeric;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.UI;
using Rhino.UI.Controls;
using UnitsNet;

namespace Rasm.RhinoCommon.UI.Inputs;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ChoiceItem<T>(T Value, string Caption) where T : notnull {
    public Option<IconResource> Icon { get; init; }

    public override string ToString() => LocalText.Of(Caption).Local;
}

public sealed record ValueRow<TControl, T>(Func<TControl> Make, Func<TControl, RowScope, IO<Eto.Forms.BindableBinding<TControl, Option<T>>>> Binding, RowValue<T> Value)
    : IRow<ValueRow<TControl, T>>
    where TControl : Eto.Forms.Control
    where T : notnull {
    public Func<TControl, bool> Previewing { get; init; } = static _ => false;
    public Option<Func<TControl, HostEvent<Unit>>> Committing { get; init; }
    public Option<Func<TControl, HostEvent<Unit>>> Cancelling { get; init; }
    public Func<TControl, Option<T>, RowScope, IO<Unit>> Shaped { get; init; } = static (_, _, _) => IO.pure(unit);
    public Func<TControl, IO<Unit>> Attached { get; init; } = static _ => IO.pure(unit);
    public Func<RowScope, Seq<HostEvent<Unit>>> Changes { get; init; } = static _ => [];
    public Option<Func<RowEditor<T>, Seq<Seq<Command<Invoke>>>>> Menu { get; init; }

    public RowShape Shape { get; init; } = RowShape.Inline;

    static IO<RowCells> IRow<ValueRow<TControl, T>>.Realize(IO<ValueRow<TControl, T>> latest, LocalizeStringPair label, RowScope scope)
        => from first in latest
           from editor in RowEditor<T>.Open(latest.Map(static row => row.Value))
           from control in use(first.Make)
           from attached in first.Attached(control)
           from binding in first.Binding(control, scope)
           from show in Values.Bound(control, binding, first.Previewing, first.Committing.Map(committing => committing(control)), editor.Edited)
           let shown =
               from row in latest
               from value in editor.Shown
               from shaped in row.Shaped(control, value, scope)
               from written in show(value)
               select unit
           from cancelled in first.Cancelling.Traverse(cancelling => cancelling(control).Within(_ => editor.Edited(new Edit<T>.Cancel()) >> shown)).As()
           from changes in Subscriptions.Merged(first.Changes(scope)).Attach(_ => shown.OnUiThread())
           from following in editor.Following(shown)
           from menu in first.Menu.Traverse(menu => CommandHost.Open(menu(editor), scope)).As()
           select new RowCells(control, shown >> following) { Menu = menu };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Values {

    // --- [BINDING]

    internal static IO<Func<Option<T>, IO<Unit>>> Bound<TControl, T>(
        TControl control, Eto.Forms.BindableBinding<TControl, Option<T>> binding, Func<TControl, bool> previewing, Option<HostEvent<Unit>> committing, Func<Edit<T>, IO<Unit>> edited)
        where TControl : Eto.Forms.Control
        where T : notnull
        => from state in IO.lift(static () => Ref((Shown: Option<T>.None, Previewed: Option<T>.None)))
           let entered = fun((T value) =>
               from applies in IO.lift(() => !previewing(control))
               from held in state.Exchange(held => applies ? (Shown: Some(value), Previewed: None) : held with { Previewed = Some(value) })
               from sent in when(applies ? held.Previewed.IsSome || held.Shown != Some(value) : (held.Previewed | held.Shown) != Some(value), edited(new Edit<T>.Changed(applies, value))).As()
               select unit)
           from dual in use(() => binding.Bind(Eto.Forms.Binding.Delegate(() => state.Value.Shown, held => Session.Run(held.Traverse(entered).As()))), static dual => dual.Unbind())
           from commits in committing.Traverse(signal => signal.Within(_ =>
               from value in IO.lift(() => dual.Destination.DataValue)
               from before in state.Exchange(held => (Shown: held.Previewed.IsSome ? value : held.Shown, Previewed: None))
               from sent in when(before.Previewed.IsSome, value == before.Shown
                   ? edited(new Edit<T>.Cancel())
                   : value.Traverse(held => edited(new Edit<T>.Changed(Applies: true, held))).As().Map(unit)).As()
               select unit)).As()
           select (Func<Option<T>, IO<Unit>>)(value =>
               from before in state.Exchange(held => value.IsSome && held.Previewed == value ? held : (Shown: value, Previewed: None))
               from updated in unless(IO.lift(() => value.IsSome && (before.Previewed == value || (before.Shown.IsSome && dual.Destination.DataValue == value))), IO.lift(() => dual.Update())).As()
               select unit);

    internal static Eto.Forms.BindableBinding<TField, Option<double>> Numeric<TField>(TField field) where TField : NumericUpDownWithUnitParsing
        => Numeric(field, Atom(Option<(double Exact, double Shown)>.None));

    private static Eto.Forms.BindableBinding<TField, Option<double>> Numeric<TField>(TField field, Atom<Option<(double Exact, double Shown)>> written) where TField : NumericUpDownWithUnitParsing
        => new(field,
            held => held.IsAlternateTextVisible ? None : Some(written.Value.Filter(number => number.Shown == held.Value).Map(static number => number.Exact).IfNone(held.Value)),
            (held, value) => {
                (held.AlternateText, held.IsAlternateTextVisible) = (LocalText.Varies, value.IsNone);
                value.Iter(number => held.Value = number);
                written.Swap(_ => value.Map(number => (Exact: number, Shown: held.Value)));
            },
            static (held, handler) => held.ValueChanged += handler,
            static (held, handler) => held.ValueChanged -= handler);

    internal static bool Stepping(NumericUpDownWithUnitParsing field) => field.IsStepping || field.IsTextChanging;

    internal static IO<Unit> Digits(NumericUpDownWithUnitParsing field)
        => HostTheme.Applied(field, IHostPlatform.Current.Digits(field));

    internal static TField Fielded<TField>(TField field) where TField : NumericUpDownWithUnitParsing {
        (field.ValueUpdateMode, field.HideAlternateTextWhenValueChanges) = (NumericUpDownWithUnitParsing.UpdateModeWhenInPanel | NumericUpDownWithUnitParsingUpdateMode.OnValueChange, true);
        return field;
    }

    // --- [TOGGLES]

    public static ValueRow<Eto.Forms.CheckBox, bool> Check(RowValue<bool> value)
        => new(static () => new Eto.Forms.CheckBox(), static (box, _) => IO.pure(box.CheckedBinding.Convert(static held => Optional(held), static held => held.ToNullable())), value) {
            Shaped = static (box, current, _) => IO.lift(() => { box.ThreeState = current.IsNone; }),
        };

    // --- [CHOICES]

    public static ValueRow<Eto.Forms.DropDown, T> Choice<T>(RowValue<T> value, Seq<ChoiceItem<T>> items) where T : notnull
        => Listed(value, _ => IO.pure(items));

    public static Seq<ChoiceItem<T>> Items<T>(Func<T, string> caption) where T : class, ISmartEnum<string, T, ValidationError>
        => toSeq(T.Items).Map(item => new ChoiceItem<T>(item, caption(item))).Strict();

    public static ValueRow<Eto.Forms.SegmentedButton, Seq<T>> Flags<T>(RowValue<Seq<T>> value, Seq<ChoiceItem<T>> items) where T : notnull
        => new(static () => new Eto.Forms.SegmentedButton { SelectionMode = Eto.Forms.SegmentedSelectionMode.Multiple },
            static (strip, _) =>
                from released in Products.Released(() => Emptied(strip))
                select new Eto.Forms.BindableBinding<Eto.Forms.SegmentedButton, Option<Seq<T>>>(strip,
                    static held => Segments<T>(held).Map(static segments => segments.Filter(static segment => segment.First.Selected).Map(static segment => segment.Second.Value).Strict()),
                    static (held, wanted) => Segments<T>(held).Iter(segments => segments.Iter(segment => segment.First.Selected = wanted.Exists(chosen => Enumerable.Contains(chosen, segment.Second.Value)))),
                    static (held, handler) => held.SelectedItemsChanged += handler,
                    static (held, handler) => held.SelectedItemsChanged -= handler),
            value) {
            Shaped = (strip, _, _) =>
                from icons in Icons.Frames(items.Choose(static item => item.Icon), IconSlot.PanelButton)
                from stocked in unless(strip.Tag is Seq<ChoiceItem<T>> held && held == items, IO.lift(() => {
                    Emptied(strip);
                    items.Iter(item => strip.Items.Add(new Eto.Forms.ButtonSegmentedItem { Text = item.Icon.IsSome ? "" : item.ToString(), ToolTip = item.ToString() }));
                    strip.Tag = items;
                })).As()
                from drawn in IO.lift(() => Segments<T>(strip).Iter(segments => segments.Iter(segment => segment.First.Image = segment.Second.Icon.Bind(icons.Find).ValueUnsafe())))
                select unit,
            Changes = static _ => [HostTheme.Changed],
        };

    private static Option<Seq<(Eto.Forms.SegmentedItem First, ChoiceItem<T> Second)>> Segments<T>(Eto.Forms.SegmentedButton strip) where T : notnull
        => strip.Tag is Seq<ChoiceItem<T>> items ? Some(toSeq(strip.Items).Zip(items).Strict()) : None;

    private static void Emptied(Eto.Forms.SegmentedButton strip) {
        Seq<Eto.Forms.SegmentedItem> prior = toSeq(strip.Items).Strict();
        strip.Tag = null;
        strip.Items.Clear();
        prior.Iter(static segment => segment.Dispose());
    }

    private static readonly Comparer<string> s_logical = Comparer<string>.Create(Localization.LogicalSort);

    public static ValueRow<Eto.Forms.DropDown, Guid> Component<TComponent>(RowValue<Guid> value, Func<RhinoDoc, IEnumerable<TComponent>> table) where TComponent : ModelComponent
        => Listed(value, scope => scope.DocumentIO.Map(doc => toSeq(toSeq(table(doc))
            .Filter(static component => !component.IsDeleted && !component.IsSystemComponent)
            .Map(static component => new ChoiceItem<Guid>(component.Id, component.Name))
            .OrderBy(static item => item.Caption, s_logical)))) with {
            Changes = static scope => HostTheme.Changed.Cons(
                from doc in scope.Document.ToSeq()
                from changed in s_tables.GetValueOrDefault(typeof(TComponent))
                select changed.In(doc.RuntimeSerialNumber).Signal),
        };

    public static ValueRow<Eto.Forms.EnumDropDown<T?>, T> Enumerated<T>(RowValue<T> value) where T : struct, Enum
        => new(static () => new Eto.Forms.EnumDropDown<T?> { GetText = static held => Conversions.Unset(Optional(held).Map(static value => LocalText.Of(value.ToString()).Local)) },
            static (drop, _) => IO.pure(drop.SelectedValueBinding.Convert(static held => Optional(held), static held => held.ToNullable())), value);

    private static ValueRow<Eto.Forms.DropDown, T> Listed<T>(RowValue<T> value, Func<RowScope, IO<Seq<ChoiceItem<T>>>> items) where T : notnull
        => new(static () => new Eto.Forms.DropDown {
            ItemTextBinding = Eto.Forms.Binding.Delegate<(ChoiceItem<T> Item, Icon? Image), string>(static item => item.Item.Caption),
            ItemImageBinding = Eto.Forms.Binding.Delegate<(ChoiceItem<T> Item, Icon? Image), Image?>(static item => item.Image),
        },
            static (drop, _) => IO.pure(new Eto.Forms.BindableBinding<Eto.Forms.DropDown, Option<T>>(drop,
                static held => Optional(held.SelectedValue).Map(static item => ((ChoiceItem<T> Item, Icon? Image))item).Map(static item => item.Item.Value),
                static (held, wanted) => held.SelectedValue = wanted.Bind(chosen => Stocked<T>(held).Find(item => EqualityComparer<T>.Default.Equals(item.Item.Value, chosen))).Map<object>(static item => item).ValueUnsafe(),
                static (held, handler) => held.SelectedValueChanged += handler,
                static (held, handler) => held.SelectedValueChanged -= handler)),
            value) {
            Shaped = (drop, _, scope) =>
                from listed in items(scope)
                from icons in Icons.Frames(listed.Choose(static item => item.Icon), IconSlot.DropDownItem)
                let stock = listed.Map(item => (Item: item with { Caption = LocalText.Of(item.Caption).Local }, Image: item.Icon.Bind(icons.Find).ValueUnsafe())).Strict()
                from stocked in unless(Stocked<T>(drop) == stock, IO.lift(() => { drop.DataStore = [.. stock]; })).As()
                select unit,
            Changes = static _ => [HostTheme.Changed],
        };

    private static Seq<(ChoiceItem<T> Item, Icon? Image)> Stocked<T>(Eto.Forms.DropDown drop) where T : notnull
        => toSeq((drop.DataStore ?? []).Cast<(ChoiceItem<T> Item, Icon? Image)>());

    private static readonly FrozenDictionary<Type, Seq<DocumentEvent<uint>>> s_tables = new Dictionary<Type, Seq<DocumentEvent<uint>>> {
        [typeof(Layer)] = [Table<LayerTableEventArgs>(static h => RhinoDoc.LayerTableEvent += h, static h => RhinoDoc.LayerTableEvent -= h, static args => args.Document)],
        [typeof(Linetype)] = [Table<LinetypeTableEventArgs>(static h => RhinoDoc.LinetypeTableEvent += h, static h => RhinoDoc.LinetypeTableEvent -= h, static args => args.Document)],
        [typeof(HatchPattern)] = [Table<HatchPatternTableEventArgs>(static h => RhinoDoc.HatchPatternTableEvent += h, static h => RhinoDoc.HatchPatternTableEvent -= h, static args => args.Document)],
        [typeof(SectionStyle)] = [Table<SectionStyleTableEventArgs>(static h => RhinoDoc.SectionStyleTableEvent += h, static h => RhinoDoc.SectionStyleTableEvent -= h, static args => args.Document)],
        [typeof(DimensionStyle)] = [Table<DimStyleTableEventArgs>(static h => RhinoDoc.DimensionStyleTableEvent += h, static h => RhinoDoc.DimensionStyleTableEvent -= h, static args => args.Document)],
        [typeof(InstanceDefinition)] = [Table<InstanceDefinitionTableEventArgs>(static h => RhinoDoc.InstanceDefinitionTableEvent += h, static h => RhinoDoc.InstanceDefinitionTableEvent -= h, static args => args.Document)],
        [typeof(Group)] = [Table<GroupTableEventArgs>(static h => RhinoDoc.GroupTableEvent += h, static h => RhinoDoc.GroupTableEvent -= h, static args => args.Document)],
        [typeof(Material)] = [
            Table<MaterialTableEventArgs>(static h => RhinoDoc.MaterialTableEvent += h, static h => RhinoDoc.MaterialTableEvent -= h, static args => args.Document),
            Table<RhinoDoc.RenderContentTableEventArgs>(static h => RhinoDoc.RenderMaterialsTableEvent += h, static h => RhinoDoc.RenderMaterialsTableEvent -= h, static args => args.Document),
        ],
    }.ToFrozenDictionary();

    private static DocumentEvent<uint> Table<TArgs>(
        Action<EventHandler<TArgs>> add, Action<EventHandler<TArgs>> remove, Func<TArgs, RhinoDoc?> document, [CallerArgumentExpression(nameof(add))] string label = "")
        => Subscriptions.On(add, remove, label).Choose(args => Conversions.Serial(document(args))).Documents(static serial => serial);

    // --- [MOMENTS]

    public static ValueRow<Eto.Forms.DateTimePicker, LocalDateTime> Moment(RowValue<LocalDateTime> value, Eto.Forms.DateTimePickerMode part, DateInterval limits)
        => new(() => new Eto.Forms.DateTimePicker { Mode = part },
            static (picker, _) => IO.pure(picker.ValueBinding.Convert(static held => Conversions.Present(held), static held => held.Map(static wall => wall.ToDateTimeUnspecified()).ToNullable())),
            value) {
            Shaped = (picker, _, _) => IO.lift(() => {
                (picker.MinDate, picker.MaxDate) = (limits.Start.ToDateTimeUnspecified(), limits.End.PlusDays(1).AtMidnight().PlusTicks(-1).ToDateTimeUnspecified());
            }),
        };

    // --- [COLORS]

    public static ValueRow<Eto.Forms.ColorPicker, Color4f> Swatch(RowValue<Color4f> value)
        => new(static () => new Eto.Forms.ColorPicker { AllowAlpha = true },
            static (picker, _) => IO.pure(Colored(picker)),
            value) {
            Previewing = Picking,
            Committing = Some<Func<Eto.Forms.ColorPicker, HostEvent<Unit>>>(static picker => IHostPlatform.Current.Picked(picker)),
            Menu = Some(fun(static (RowEditor<Color4f> editor) => Seq(Seq(Named(editor.Shown, editor.Edited))))),
        };

    internal static Eto.Forms.BindableBinding<Eto.Forms.ColorPicker, Option<Color4f>> Colored(Eto.Forms.ColorPicker picker)
        => picker.ValueBinding.Convert(static held => Some(new Color4f(held.R, held.G, held.B, held.A)), held => held.Map(static color => color.ToEto()).IfNone(picker.Value));

    internal static bool Picking(Eto.Forms.ColorPicker picker) => IHostPlatform.Current.PicksPreview;

    public static ValueRow<DisplayAndPrintColorPicker, ColorPair> DisplayAndPrint(
        RowValue<ColorPair> value, LanguageExt.HashSet<DisplayAndPrintColorSourceMode> offered, Option<ColorPair> resolved)
        => new(static () => new DisplayAndPrintColorPicker { PickerMode = DisplayAndPrintColorPickerMode.Dual }, static (picker, _) => IO.lift(static () => Ref(Option<PropertyChangedEventHandler>.None)).Map(adapter => Paired(picker, adapter)), value) {
            Shaped = (picker, _, _) => IO.lift(() => {
                (picker.ShowByLayer, picker.ShowByObject, picker.ShowByParent, picker.ShowViewport, picker.ShowNone) = (
                    offered.Contains(DisplayAndPrintColorSourceMode.ByLayer), offered.Contains(DisplayAndPrintColorSourceMode.ByObject),
                    offered.Contains(DisplayAndPrintColorSourceMode.ByParent), offered.Contains(DisplayAndPrintColorSourceMode.Viewport),
                    offered.Contains(DisplayAndPrintColorSourceMode.None));
                resolved.Iter(held => (picker.DisplayResolvedColor, picker.PrintResolvedColor) = (held.Display.Color.ToEto(), held.Print.Color.ToEto()));
            }),
        };

    private static Eto.Forms.BindableBinding<DisplayAndPrintColorPicker, Option<ColorPair>> Paired(DisplayAndPrintColorPicker picker, Ref<Option<PropertyChangedEventHandler>> adapter)
        => new(picker,
            static held => Conversions.Present(!held.DisplayVaries && !held.PrintVaries,
                new ColorPair(new ColorSource(held.DisplaySourceMode, held.DisplayColor.ToSystemDrawing()), new ColorSource(held.PrintSourceMode, held.PrintColor.ToSystemDrawing()))),
            static (held, value) => value.Match(
                Some: pair => (held.DisplaySourceMode, held.DisplayColor, held.PrintSourceMode, held.PrintColor, held.LinkPrintToDisplay, held.DisplayVaries, held.PrintVaries) =
                    (pair.Display.Source, pair.Display.Color.ToEto(), pair.Print.Source, pair.Print.Color.ToEto(), pair.Display == pair.Print, false, false),
                None: () => (held.DisplayVaries, held.PrintVaries) = (true, true)),
            (held, handler) => held.PropertyChanged += atomic(() => (adapter.Value = Some<PropertyChangedEventHandler>((sender, args) => {
                (held.DisplayVaries, held.PrintVaries) = (
                    held.DisplayVaries && args.PropertyName is not (nameof(held.DisplaySourceMode) or nameof(held.DisplayColor)),
                    held.PrintVaries && args.PropertyName is not (nameof(held.PrintSourceMode) or nameof(held.PrintColor)));
                handler(sender, EventArgs.Empty);
            })).ValueUnsafe()),
            (held, _) => atomic(() => adapter.Value).Iter(handler => held.PropertyChanged -= handler));

    internal static Command<Invoke> Named(IO<Option<Color4f>> current, Func<Edit<Color4f>, IO<Unit>> edited)
        => new Command<Invoke>.Run(new CommandAppearance("color-named", "Named Colors…"), new Invoke.Effect(scope =>
            from shown in current.Bind(static held => IO.lift(Conversions.Required(held)))
            from document in scope.DocumentIO
            from edit in Showing.ShowColorDialog(document, shown, allowAlpha: true, Some(NamedColorList.Default), Some<Func<Color4f, IO<Unit>>>(color => edited(new Edit<Color4f>.Changed(Applies: false, color))))
                .Map<Edit<Color4f>>(static chosen => new Edit<Color4f>.Changed(Applies: true, chosen))
                | @catch(static error => error.Is(Errors.Cancelled), static _ => IO.pure<Edit<Color4f>>(new Edit<Color4f>.Cancel()))
            from sent in edited(edit)
            select unit)) { Enabled = new RowRule(_ => current.Map(static held => held.IsSome)) };

    // --- [NUMBERS]

    public static ValueRow<ScaledField, double> Number(RowValue<double> value, NumberRange range)
        => new(() => Fielded(new ScaledField(range)), static (field, _) => IO.pure(Numeric(field)), value) {
            Previewing = Stepping,
            Shaped = (field, _, _) => field.Ranged(range),
            Attached = Digits,
        };

    public static ValueRow<NumericUpDownWithUnitParsing, UnitsNet.Length> Distance(RowValue<UnitsNet.Length> value, UnitsNet.Length low, UnitsNet.Length high, Space space)
        => new(static () => Fielded(new NumericUpDownWithUnitParsing()),
            (field, scope) =>
                from doc in scope.DocumentIO
                from measured in NumberFields.Measured(doc, space, field)
                select Numeric(field).Convert(
                    held => held.Map(number => Quantities.From(number, space.Read(doc).LengthUnit)),
                    held => held.Map(length => Quantities.As(length, space.Read(doc).LengthUnit))),
            value) {
            Previewing = Stepping,
            Shaped = (field, _, scope) => scope.DocumentIO.Bind(doc => IO.lift(() => {
                (field.MinValue, field.MaxValue) = (Quantities.As(low, space.Read(doc).LengthUnit), Quantities.As(high, space.Read(doc).LengthUnit));
            })),
            Attached = Digits,
            Changes = static scope => scope.Document.ToSeq().Map(static doc => Documents.PropertiesChanged.Documents().In(doc.RuntimeSerialNumber).Signal),
        };

    public static ValueRow<NumericUpDownWithUnitParsing, Angle> Turn(RowValue<Angle> value)
        => new(static () => Fielded(new NumericUpDownWithUnitParsing { Suffix = "°", MaximumDecimalPlaces = 3 }),
            static (field, _) => IO.pure(Numeric(field).Convert(
                static held => held.Map(static degrees => Angle.FromDegrees(Quantities.Exact(degrees))),
                static held => held.Map(static angle => angle.Degrees.ToDouble()))),
            value) {
            Previewing = Stepping,
            Attached = Digits,
        };

    // --- [TEXT]

    public static ValueRow<Eto.Forms.TextBox, string> Line(RowValue<string> value)
        => new(static () => new Eto.Forms.TextBox(), static (box, _) => IO.pure(new Eto.Forms.BindableBinding<Eto.Forms.TextBox, Option<string>>(box,
                static held => Optional(held.Text),
                static (held, text) => held.Text = Conversions.Unset(text),
                static (held, handler) => held.TextChanged += handler,
                static (held, handler) => held.TextChanged -= handler)),
            value) {
            Previewing = static box => box.HasFocus,
            Committing = Some<Func<Eto.Forms.TextBox, HostEvent<Unit>>>(Entries.Committing),
            Cancelling = Some<Func<Eto.Forms.TextBox, HostEvent<Unit>>>(Entries.Cancelling),
            Shaped = static (box, current, _) => IO.lift(() => { box.PlaceholderText = current.IsNone ? LocalText.Varies : ""; }),
        };
}
