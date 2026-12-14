using System.Drawing;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.Runtime;
using Rhino.UI;
using SuperLinq;
using UnitsNet;

namespace Rasm.RhinoCommon.Commands;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LabelPair(string Off, string On) {
    public static readonly LabelPair NoYes = new("No", "Yes");
    public static readonly LabelPair OffOn = new("Off", "On");
}

public sealed record AddedOption<T>(int Index, Func<CommandLineOption, IO<T>> Read);

public sealed record OptionType<T>(Func<GetBaseClass, LocalizeStringPair, T, IO<AddedOption<T>>> Add) {
    public OptionType<TOut> Map<TOut>(Func<T, TOut> to, Func<TOut, T> from)
        => new((getter, name, initial) => Add(getter, name, from(initial)).Map(added => new AddedOption<TOut>(added.Index, option => added.Read(option).Map(to))));
}

public sealed record OptionSpec<T>(string Caption, Func<GetBaseClass, LocalizeStringPair, IO<AddedOption<T>>> Add) {
    public bool Varies { get; init; }

    internal OptionSpec<TOut> Bind<TOut>(Func<T, IO<TOut>> next)
        => new(Caption, (getter, name) => Add(getter, name).Map(added => new AddedOption<TOut>(added.Index, option => added.Read(option).Bind(next)))) { Varies = Varies };
}

public sealed class PointOption {
    private readonly Func<GetPoint, IO<Unit>> _attach;

    private PointOption(Func<GetPoint, IO<Unit>> attach) => _attach = attach;

    internal IO<Unit> Attach(GetPoint getter) => _attach(getter);

    [SupportedOSPlatform("macos27.0")]
    public static IO<TResult> Distance<TResult>(
        RhinoDoc document, string caption, UnitsNet.Length initial, Option<UnitsNet.Length> minimum, Option<UnitsNet.Length> maximum, Func<PointOption, IO<UnitsNet.Length>, IO<TResult>> body)
        => IO.lift(() => Viewports.Units(document, Optional(document.Views.ActiveView).Map(static view => view.ActiveViewport)))
            .Bind(documentUnit => With(caption, Quantities.As(initial, documentUnit), minimum.Map(value => Quantities.As(value, documentUnit)), maximum.Map(value => Quantities.As(value, documentUnit)),
                rasm_rhino_number_format.distance, (option, read) => body(option, read.Map(value => Quantities.From(value, documentUnit)))));

    [SupportedOSPlatform("macos27.0")]
    public static IO<TResult> Angle<TResult>(
        string caption, Angle initial, UnitsNet.Units.AngleUnit unit, Option<Angle> minimum, Option<Angle> maximum, Func<PointOption, IO<Angle>, IO<TResult>> body) {
        double Measured(Angle value) => value.As(unit).ToDouble();
        return With(caption, Measured(initial), minimum.Map(Measured), maximum.Map(Measured),
            unit switch { UnitsNet.Units.AngleUnit.Degree => rasm_rhino_number_format.degrees, UnitsNet.Units.AngleUnit.Radian => rasm_rhino_number_format.radians, _ => rasm_rhino_number_format.general },
            (option, read) => body(option, read.Map(value => UnitsNet.Angle.From(Quantities.Exact(value), unit))));
    }

    [SupportedOSPlatform("macos27.0")]
    private static unsafe IO<TResult> With<TResult>(
        string caption, double initial, Option<double> minimum, Option<double> maximum, rasm_rhino_number_format format, Func<PointOption, IO<double>, IO<TResult>> body)
        => from name in OptionType.Named(caption)
           from value in IO.lift(() => {
               double[] pinned = GC.AllocateArray<double>(1, pinned: true);
               pinned[0] = initial;
               return pinned;
           })
           from result in body(new PointOption(getter => Native.Call<int>(caption, (_, index) => {
               fixed (double* held = value)
               fixed (char* english = name.English, localized = name.Local) {
                   rasm_rhino_status status = NativeMethods.rasm_rhino_input_option_number((void*)Interop.NativeNonConstPointer(getter),
                       (ushort*)english, (nuint)name.English.Length, (ushort*)localized, (nuint)name.Local.Length, held,
                       Conversions.Unset(minimum), Conversions.Unset(maximum), format, index);
                   GC.KeepAlive(getter);
                   return status;
               }
           }).Map(unit)), IO.lift(() => value[0]).OnUiThread())
           select result;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class OptionType {

    // --- [VALUES]

    public static OptionType<Color> Swatch { get; } =
        Held<Color, OptionColor>(static initial => new OptionColor(initial), static (getter, name, holder) => getter.AddOptionColor(name, ref holder), static holder => holder.CurrentValue);

    public static OptionType<bool> Toggle(LabelPair labels)
        => new((getter, name, initial) =>
            from offName in Named(labels.Off)
            from onName in Named(labels.On)
            from added in Held<bool, OptionToggle>(
                value => new OptionToggle(value, offName, onName), static (host, option, holder) => host.AddOptionToggle(option, ref holder), static holder => holder.CurrentValue).Add(getter, name, initial)
            select added);

    public static OptionType<double> Number(Option<double> minimum, Option<double> maximum)
        => Held<double, OptionDouble>(
            initial => new OptionDouble(initial, Conversions.Unset(minimum), Conversions.Unset(maximum)),
            static (getter, name, holder) => getter.AddOptionDouble(name, ref holder),
            static holder => holder.CurrentValue);

    public static OptionType<int> Integer(Option<int> minimum, Option<int> maximum)
        => Held<int, OptionInteger>(
            initial => (minimum.ToNullable(), maximum.ToNullable()) switch {
                ( { } low, { } high) => new OptionInteger(initial, low, high),
                ( { } low, null) => new OptionInteger(initial, setLowerLimit: true, low),
                (null, { } high) => new OptionInteger(initial, setLowerLimit: false, high),
                (null, null) => new OptionInteger(initial),
            },
            static (getter, name, holder) => getter.AddOptionInteger(name, ref holder),
            static holder => holder.CurrentValue);

    public static OptionType<UnitsNet.Length> Distance(LengthUnit spaceUnit)
        => Number(None, None).Map(value => Quantities.From(value, spaceUnit), length => Quantities.As(length, spaceUnit));

    public static OptionType<string> Text(bool allowEmpty)
        => Held<string, OptionString>(initial => new OptionString(initial, allowEmpty), static (getter, name, holder) => getter.AddOptionString(name, ref holder), static holder => holder.CurrentValue);

    public static OptionType<TItem> List<TItem>(Seq<TItem> items, Func<TItem, string> caption) where TItem : notnull
        => new((getter, name, initial) =>
            from current in IO.lift(() => Conversions.Required(Conversions.Present(items.IndexOf(initial)), subject: initial))
            from values in items.MapM(item => Named(caption(item)))
            from index in IO.lift(Indexed(getter.AddOptionList(name, values, current)))
            select new AddedOption<TItem>(index, option => IO.lift(() => Conversions.Required(items.At(option.CurrentListOptionIndex)))));

    private static OptionType<T> Held<T, THolder>(Func<T, THolder> create, Func<GetBaseClass, LocalizeStringPair, THolder, int> add, Func<THolder, T> current) where THolder : class, IDisposable
        => new((getter, name, initial) =>
            from holder in use(() => create(initial))
            from index in IO.lift(Indexed(add(getter, name, holder)))
            select new AddedOption<T>(index, _ => IO.lift(() => current(holder))));

    // --- [REGISTRATION]

    internal static IO<LocalizeStringPair> Named(string english)
        => IO.lift(() => Conversions.Required(RhinoGet.StringToCommandOptionName(english, LocalText.Of(english).Local)));

    internal static Fin<int> Indexed(int index)
        => Fault.Unless(index > 0, RhinoReason.Declined, index).Map(_ => index);
}

public static class OptionSpec {
    public static OptionSpec<T> Plain<T>(string caption, Option<string> value, bool hidden, Func<CommandLineOption, IO<T>> chosen)
        => new(caption, (getter, name) => IO.lift(() => OptionType.Indexed(getter.AddOption(name, value.Map(static text => new LocalizeStringPair(text, text)).ValueUnsafe(), hidden)))
            .Map(index => new AddedOption<T>(index, chosen)));

    public static OptionSpec<T> Of<T, TValue>(string caption, OptionType<TValue> type, TValue initial, Func<TValue, IO<T>> chosen)
        => new(caption, (getter, name) => type.Add(getter, name, initial).Map(added => new AddedOption<T>(added.Index, option => added.Read(option).Bind(chosen))));

    public static IO<OptionSpec<T>> Seeded<T, TValue>(string caption, OptionType<TValue> type, Preference<TValue> preference, Func<TValue, IO<T>> chosen)
        => preference.Read.Map(held => Of(caption, type, held, value => preference.Write(value) >> chosen(value)));
}

public static class CommandOptions {
    public static IO<TResult> Using<T, TResult>(GetBaseClass getter, Seq<OptionSpec<T>> options, Func<IO<T>, IO<TResult>> body)
        => options.MapM(option => Register(getter, option)).Bind(added => body(Chosen(getter, toHashMap(added.Map(static row => (row.Index, row)))))).Bracket();

    private static IO<AddedOption<T>> Register<T>(GetBaseClass getter, OptionSpec<T> option)
        => from name in OptionType.Named(option.Caption)
           from added in option.Add(getter, name)
           from varied in IO.lift(() => getter.SetOptionVaries(added.Index, option.Varies))
           select added;

    private static IO<T> Chosen<T>(GetBaseClass getter, HashMap<int, AddedOption<T>> added)
        => from option in IO.lift(() => Conversions.Required(getter.Option()))
           from row in IO.lift(Conversions.Required(added.Find(option.Index)))
           from value in row.Read(option)
           select value;
}
