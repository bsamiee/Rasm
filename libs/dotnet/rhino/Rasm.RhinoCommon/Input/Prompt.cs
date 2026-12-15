using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.Commands;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.UI;

namespace Rasm.RhinoCommon.Input;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Prompt<T>(string Text) {
    public Option<PromptOptions<T>> Options { get; init; }
    public Accepts<T> Accepts { get; init; } = new();
    public bool TransparentCommands { get; init; } = true;

    public abstract IO<T> Ask(RhinoDoc doc);
}

public sealed record Prompt<TAnswer, T>(string Text, Request<TAnswer> Request, Func<TAnswer, IO<T>> Answered) : Prompt<T>(Text) {
    public override IO<T> Ask(RhinoDoc doc) => Request.Ask(doc, new Asked<T>(Text, Options, Accepts, TransparentCommands), Answered);
}

public abstract record Request<TAnswer> {
    internal abstract IO<T> Ask<T>(RhinoDoc doc, Asked<T> asked, Func<TAnswer, IO<T>> answered);
}

public sealed record PromptOptions<T> {
    internal Seq<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Rows { get; init; }

    internal PromptOptions<TOut> Bind<TOut>(Func<T, IO<TOut>> next)
        => new() { Rows = Rows.Map<Func<GetBaseClass, RhinoDoc, IO<PromptOption<TOut>>>>(add => (getter, doc) => add(getter, doc).Map(option => option.Bind(next))) };
}

internal sealed record PromptOption<T>(int Index, Func<CommandLineOption, IO<T>> Chosen) {
    public PromptOption<TOut> Bind<TOut>(Func<T, IO<TOut>> next) => new(Index, option => Chosen(option).Bind(next));
}

internal sealed record Route<T>(GetResult Result, IO<T> Then) {
    public IO<Unit> Enable { get; init; } = unitIO;
}

internal sealed record Asked<T>(string Text, Option<PromptOptions<T>> Options, Accepts<T> Accepts, bool TransparentCommands) {

    // --- [TEXT]

    public string Shown => LocalText.Of(Text).Local;

    public bool Closes => Options.IsNone && Accepts == new Accepts<T>();

    // --- [RUNS]

    public IO<T> Run<TGetter>(RhinoDoc doc, Func<TGetter> create, Func<TGetter, PromptWake, IO<GetResult>> get, Func<TGetter, Seq<Route<T>>> own)
        where TGetter : GetBaseClass
        => (from unique in IO.lift(Conversions.Unique(Accepts.Values, static value => value.Result))
            from getter in use(create)
            from wake in IO.lift(static () => new PromptWake())
            from prompted in IO.lift(() => getter.SetCommandPrompt(Shown))
            from transparent in IO.lift(() => getter.EnableTransparentCommands(TransparentCommands))
            let accepted = Routes(getter, doc, wake, own(getter))
            from enabled in accepted.MapM(static route => route.Enable)
            from options in Options.ToSeq().Bind(static held => held.Rows).MapM(add => add(getter, doc))
            from watched in Accepts.Changed.Traverse(changed => changed.Signal.Within(_ => wake.Changed)).As()
            from result in get(getter, wake)
            from answer in Routed(accepted + Seq(new Route<T>(GetResult.Option, Chosen(getter, options))), result, wake)
            select answer).Bracket();

    public IO<T> Closed<TValue>(IO<(Result Result, TValue Value)> get, Func<TValue, IO<T>> answered)
        => get.Bracket().Bind(got => got.Result switch {
            Result.Nothing => Accepts.Nothing.Map(static nothing => nothing.Then).IfNone(() => IO.fail<T>(Fault.Of(RhinoReason.Nothing, Text))),
            var ended => IO.lift(ended.ToFin(Text)).Bind(_ => answered(got.Value)),
        });

    internal Asked<TOut> Bind<TOut>(Func<T, IO<TOut>> next) => new(Text, Options.Map(held => held.Bind(next)), Accepts.Bind(next), TransparentCommands);

    // --- [ROUTES]

    private Seq<Route<T>> Routes(GetBaseClass getter, RhinoDoc doc, PromptWake wake, Seq<Route<T>> own)
        => own + Seq(
            Accepts.Nothing.Map(nothing => new Route<T>(GetResult.Nothing, nothing.Then) {
                Enable = IO.lift(() => getter.AcceptNothing(enable: true))
                    .Bind(_ => nothing.Shown.Traverse(shown => IO.lift(() => getter.SetCommandPromptDefault(LocalText.Of(shown).Local))).As())
                    .Map(static _ => unit),
            }),
            Accepts.Undo.Map(then => new Route<T>(GetResult.Undo, then) { Enable = IO.lift(() => getter.AcceptUndo(enable: true)) }),
            Accepts.Timeout.Map(timeout => new Route<T>(GetResult.Timeout, timeout.Then) {
                Enable = IO.lift(Conversions.Whole(timeout.Wait, NodaTime.Duration.FromMilliseconds(1))).Bind(milliseconds => IO.lift(() => getter.SetWaitDuration(milliseconds))),
            }),
            Conversions.Present(Accepts.Changed.IsSome || Accepts.Message.IsSome || own.Exists(static route => route.Result == GetResult.CustomMessage),
                new Route<T>(GetResult.CustomMessage, wake.Answer(getter, Accepts)) { Enable = IO.lift(() => getter.AcceptCustomMessage(enable: true)) }))
            .Somes()
            + Accepts.Values.Map(value => new Route<T>(value.Result, value.Read(getter, doc)) { Enable = value.Enable(getter, doc) });

    private IO<T> Routed(Seq<Route<T>> routes, GetResult result, PromptWake wake)
        => wake.Failure.Match(
            Some: IO.fail<T>,
            None: () => routes.Find(route => route.Result == result).Match(
                Some: route => result is GetResult.CustomMessage or GetResult.Timeout
                    ? route.Then
                    : Accepts.Refused.Map(refusal => route.Then | @catch(Refuses, refusal)).IfNone(route.Then),
                None: () => IO.fail<T>(result switch {
                    GetResult.Cancel => Errors.Cancelled,
                    GetResult.Nothing => Fault.Of(RhinoReason.Nothing, Text),
                    GetResult.ExitRhino => Fault.Of(RhinoReason.Exited, Text),
                    _ => Fault.Of(RhinoReason.Declined, (Text, result)),
                })));

    private static IO<T> Chosen(GetBaseClass getter, Seq<PromptOption<T>> options)
        => from chosen in IO.lift(() => Conversions.Required(getter.Option()))
           from option in IO.lift(Conversions.Required(options.Find(held => held.Index == chosen.Index), subject: chosen.EnglishName))
           from value in option.Chosen(chosen)
           select value;

    private static bool Refuses(Error error) => error.IsExpected && !error.IsCancellation && !error.EndsCommand;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PromptWake {
    private readonly Atom<Option<Error>> _failure = Atom(Option<Error>.None);

    public Option<Error> Failure => _failure.Value;

    public IO<Unit> Changed => IO.lift(() => GetBaseClass.PostCustomMessage(this)).OnMainThread;

    public IO<Unit> Fail(Error error)
        => IO.lift(() => _failure.Swap(held => held || Some(error)))
            .Bind(held => when(held.Exists(first => ReferenceEquals(first, error)), Changed).As());

    public IO<T> Answer<T>(GetBaseClass getter, Accepts<T> accepts)
        => Products.Of(getter.CustomMessage).Bind(message => message switch {
            Error error => IO.fail<T>(error),
            var other when ReferenceEquals(other, this) => accepts.Changed.Map(static changed => changed.Then).IfNone(() => IO.fail<T>(Fault.Of(RhinoReason.Mismatched, typeof(PromptWake)))),
            var other => accepts.Message.Map(then => then(other)).IfNone(() => IO.fail<T>(Fault.Of(RhinoReason.Mismatched, other.GetType()))),
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Prompt {
    public static Prompt<TAnswer, TAnswer> Of<TAnswer>(string text, Request<TAnswer> request) => new(text, request, static answer => IO.pure(answer));

    public static Prompt<TAnswer, T> Of<TAnswer, T>(string text, Request<TAnswer> request, Func<TAnswer, IO<T>> answered) => new(text, request, answered);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "NonConstPointer")]
    internal static extern nint Pointer(GetBaseClass getter);
}

public static class PromptOptions {

    // --- [LOWERING]

    public static PromptOptions<T> Of<TState, T>(Seq<Property<TState>> properties, TState state, Func<Commit<TState>, IO<T>> changed, Seq<Command<TState>> commands = default)
        where TState : notnull
        => new() {
            Rows = properties.Choose(property => StateShape.Of(property.GetType().GenericTypeArguments[^1]).Read(new Lowering<TState, T>(property, state, changed)))
                + commands.Choose(command => command.Read(new Commanding<TState, T>(state, changed))),
        };

    private static Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Lowered<TState, TValue, T>(
        Property<TState, TValue> property, TState state, Func<TValue, Commit<TState>> commit, Func<Commit<TState>, IO<T>> changed)
        where TState : notnull where TValue : notnull
        => (StateShape.Of<TValue>(), property.Domain(state), property.Read(state)) switch {
            (StateShape.Sequence or StateShape.Optional or StateShape.Record, _, _) => None,
            (_, Domain<TValue>.Offered { Items: [var off, var on] }, var read) => Some(Added(property, read, (getter, _, name) =>
                from words in IO.lift((Worded(off), Worded(on)).Apply(static (no, yes) => (No: no, Yes: yes)).As())
                from added in Toggled(getter, name, words.No, words.Yes, read.Exists(held => held.Equals(on)), flag => changed(commit(flag ? on : off)))
                select added)),
            (_, Domain<TValue>.Offered { Items: var items }, var read) => Some(Added(property, read, (getter, _, name) =>
                from words in IO.lift(items.Traverse(static item => Worded(item)).As())
                from added in Listed(getter, name, words, read.Bind(held => Conversions.Present(items.IndexOf(held))), index => IO.lift(Conversions.Required(items.At(index))).Bind(item => changed(commit(item))))
                select added)),
            (_, Domain<TValue>.Measured { Scale: var scale }, var read) => Some(Added(property, read, (getter, doc, name) =>
                from units in DocumentUnits.Read(doc)
                from added in Numbered(getter, name, scale, read.Bind(Domain<TValue>.Number), units.Length, Type.GetTypeCode(typeof(TValue)) is >= TypeCode.SByte and <= TypeCode.UInt64,
                    number => IO.lift(Domain<TValue>.Numbered(read, number).ToFin(Fault.Of(RhinoReason.Mismatched, (property.Key, number))).Bind(static made => made)).Bind(value => changed(commit(value))))
                select added)),
            (_, Domain<TValue>.Text or Domain<TValue>.File, var read) => Some(Added(property, read, (getter, doc, name) =>
                Plain(getter, name, Conversions.Present(property.In(new Snapshot<TState>(Seq(state), static (_, _) => unitIO) { Format = new QuantityFormat(LocalText.Culture) }).Text), hidden: false,
                    () => Prompt.Of(property.Name, new ValueRequest<TValue>(property.Domain(state)) { Default = read }).Ask(doc).Bind(entered => changed(commit(entered.Value)))))),
            (_, Domain<TValue>.Any, _) => None,
        };

private static Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>> Added<TState, TValue, T>(
    Property<TState, TValue> property, Option<TValue> read, Func<GetBaseClass, RhinoDoc, LocalizeStringPair, IO<PromptOption<T>>> add)
    where TState : notnull where TValue : notnull
    => (getter, doc) =>
        from name in IO.lift(Worded(property.Key, property.Name))
        from option in add(getter, doc, name)
        from varied in IO.lift(() => getter.SetOptionVaries(option.Index, read.IsNone))
        select option;

// --- [HOLDERS]

private static IO<PromptOption<T>> Toggled<T>(GetBaseClass getter, LocalizeStringPair name, LocalizeStringPair off, LocalizeStringPair on, bool initial, Func<bool, IO<T>> chosen)
    => use(() => new OptionToggle(initial, off, on)).Bind(holder => IO.lift(Indexed(getter.AddOptionToggle(name, ref holder)))
        .Map(index => new PromptOption<T>(index, _ => IO.lift(() => holder.CurrentValue).Bind(chosen))));

private static IO<PromptOption<T>> Listed<T>(GetBaseClass getter, LocalizeStringPair name, Seq<LocalizeStringPair> words, Option<int> current, Func<int, IO<T>> chosen)
    => IO.lift(() => Indexed(getter.AddOptionList(name, words, current.IfNone(0))))
        .Map(index => new PromptOption<T>(index, option => chosen(option.CurrentListOptionIndex)));

private static IO<PromptOption<T>> Colored<T>(GetBaseClass getter, LocalizeStringPair name, Option<System.Drawing.Color> initial, Func<System.Drawing.Color, IO<T>> chosen)
    => use(() => new OptionColor(Conversions.Unset(initial))).Bind(holder => IO.lift(Indexed(getter.AddOptionColor(name, ref holder)))
        .Map(index => new PromptOption<T>(index, _ => IO.lift(() => holder.CurrentValue).Bind(chosen))));

internal static IO<PromptOption<T>> Plain<T>(GetBaseClass getter, LocalizeStringPair name, Option<string> shown, bool hidden, Func<IO<T>> chosen)
    => IO.lift(() => Indexed(getter.AddOption(name, shown.Filter(CommandLineOption.IsValidOptionValueName).Map(static text => new LocalizeStringPair(text, text)).ValueUnsafe(), hidden)))
        .Map(index => new PromptOption<T>(index, _ => chosen()));

private static IO<PromptOption<T>> Numbered<T>(
    GetBaseClass getter, LocalizeStringPair name, Scale scale, Option<double> initial, LengthUnit length, bool integral, Func<double, IO<T>> chosen)
    => (Native.Available, scale.Quantity, integral) switch {
        (true, Quantity.Length or Quantity.Angle, false) => Measured(getter, name, scale, initial, length, chosen),
        (_, _, true) => use(() => Limited(scale, length, int.CreateSaturating(double.Round(scale.Quantity.Shown(initial.IfNone(0d), length))),
                static (value, low, high) => new OptionInteger(value, int.CreateSaturating(double.Ceiling(low)), int.CreateSaturating(double.Floor(high))),
                static (value, low) => new OptionInteger(value, setLowerLimit: true, int.CreateSaturating(double.Ceiling(low))),
                static (value, high) => new OptionInteger(value, setLowerLimit: false, int.CreateSaturating(double.Floor(high))),
                static value => new OptionInteger(value)))
            .Bind(holder => IO.lift(() => Indexed(getter.AddOptionInteger(name, ref holder)))
                .Map(index => new PromptOption<T>(index, _ => IO.lift(() => scale.Quantity.Based(holder.CurrentValue, length)).Bind(chosen)))),
        _ => use(() => Limited(scale, length, scale.Quantity.Shown(initial.IfNone(0d), length),
                static (value, low, high) => new OptionDouble(value, low, high),
                static (value, low) => new OptionDouble(value, setLowerLimit: true, low),
                static (value, high) => new OptionDouble(value, setLowerLimit: false, high),
                static value => new OptionDouble(value)))
            .Bind(holder => IO.lift(() => Indexed(scale.Quantity.Symbol(length).Match(
                    Some: symbol => getter.AddOptionDouble(name, ref holder, string.Create(LocalText.Culture, $"{name.Local} ({symbol})")),
                    None: () => getter.AddOptionDouble(name, ref holder))))
                .Map(index => new PromptOption<T>(index, _ => IO.lift(() => scale.Quantity.Based(holder.CurrentValue, length)).Bind(chosen)))),
    };

private static unsafe IO<PromptOption<T>> Measured<T>(GetBaseClass getter, LocalizeStringPair name, Scale scale, Option<double> initial, LengthUnit length, Func<double, IO<T>> chosen)
    => from value in IO.lift(static () => GC.AllocateArray<double>(1, pinned: true))
       from seeded in IO.lift(() => value[0] = scale.Quantity.Shown(initial.IfNone(0d), length))
       from index in IO.lift(Native.Value<int>(name.English, added => Native.Sent(name.English, english => Native.Sent(name.Local, localized => {
           rasm_rhino_number_option option = new() {
               english = english,
               localized = localized,
               value = (double*)Marshal.UnsafeAddrOfPinnedArrayElement(value, 0),
               range = Conversions.Unset((Conversions.Present(scale.Low), Conversions.Present(scale.High))
                   .Apply((low, high) => new Interval(scale.Quantity.Shown(low, length), scale.Quantity.Shown(high, length))).As()),
               format = scale.Quantity.Format,
           };
           return HostNative.rasm_rhino_number_option_add((void*)Prompt.Pointer(getter), &option, added);
       })), getter, value))
       select new PromptOption<T>(index, _ => IO.lift(() => scale.Quantity.Based(value[0], length)).Bind(chosen));

private static THolder Limited<TValue, THolder>(
    Scale scale, LengthUnit length, TValue initial, Func<TValue, double, double, THolder> both, Func<TValue, double, THolder> low, Func<TValue, double, THolder> high, Func<TValue, THolder> free)
    => (double.IsFinite(scale.Low), double.IsFinite(scale.High)) switch {
        (true, true) => both(initial, scale.Quantity.Shown(scale.Low, length), scale.Quantity.Shown(scale.High, length)),
        (true, false) => low(initial, scale.Quantity.Shown(scale.Low, length)),
        (false, true) => high(initial, scale.Quantity.Shown(scale.High, length)),
        (false, false) => free(initial),
    };

// --- [WORDS]

private static Fin<LocalizeStringPair> Worded(Key key, string name) => ScriptValue.Word(Segment(key), LocalText.Of(name).Local);

internal static Fin<LocalizeStringPair> Worded<TValue>(TValue value) where TValue : notnull
    => ScriptValue.Of(value) switch {
        ScriptValue.Named { Value: var word } => ScriptValue.Word(word, LocalText.Value(word).Local),
        ScriptValue.Quoted or ScriptValue.Number => Fault.Of(RhinoReason.Invalid, value),
    };

private static string Segment(Key key)
    => key switch {
        Key.Path { Segments: var segments } => segments.Last.Map(Segment).IfNone(key.Identifier),
        Key.Named { Name: var name } => name,
        Key.Ordinal or Key.Handle => key.Identifier,
    };

private static Fin<int> Indexed(int index) => Fault.Unless(index > 0, RhinoReason.Declined, index).Map(_ => index);

// --- [READERS]

private sealed record Lowering<TState, T>(Property<TState> Property, TState State, Func<Commit<TState>, IO<T>> Changed)
    : IShapeReader<Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>>> where TState : notnull {
    public Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Read<TValue>() where TValue : notnull
        => Property switch {
            Property<TState, bool> { Write.IsSome: true } flag => Some(Added(flag, flag.Read(State), (getter, _, name) =>
                from words in IO.lift((Worded(false), Worded(true)).Apply(static (no, yes) => (No: no, Yes: yes)).As())
                from added in Toggled(getter, name, words.No, words.Yes, flag.Read(State).IfNone(false), value => Changed(Committed(flag, value)))
                select added)),
            Property<TState, System.Drawing.Color> { Write.IsSome: true } color => Some(Added(color, color.Read(State), (getter, _, name) =>
                Colored(getter, name, color.Read(State), value => Changed(Committed(color, value))))),
            Property<TState, Point3d> { Write.IsSome: true } point => Some(Added(point, point.Read(State), (getter, doc, name) =>
                Plain(getter, name, None, hidden: false, () => Prompt.Of(point.Name, new PointRequest { Default = point.Read(State) }).Ask(doc).Bind(pick => Changed(Committed(point, pick.Point)))))),
            Property<TState, TValue> { Write.IsSome: true } typed => Lowered(typed, State, value => Committed(typed, value), Changed),
            _ => None,
        };

    private static Commit<TState> Committed<TValue>(Property<TState, TValue> property, TValue value) where TValue : notnull
        => new(property.Name, state => property.Write.ToFin(Fault.Of(RhinoReason.Missing, property.Key)).Bind(write => write(state, value)));
}

private sealed record Commanding<TState, T>(TState State, Func<Commit<TState>, IO<T>> Changed)
    : CommandReader<TState, Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>>> where TState : notnull {
    public override Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Read(Change<TState> change)
        => Some(Named(change, (getter, name) => Plain(getter, name, None, hidden: !change.Shown(State), () => Changed(new Commit<TState>(name.English, change.Apply)))));

    public override Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Read(Effect<TState> effect)
        => Some(Named(effect, (getter, name) => Plain(getter, name, None, hidden: !effect.Shown(State),
            () => IO.lift(effect.Run(State)).Bind(static run => run).Bind(_ => Changed(new Commit<TState>(name.English, static state => state))))));

    public override Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Read<TItem>(Offer<TState, TItem> offer)
        => Conversions.Present(offer.Shown(State), Named(offer, (getter, name) =>
            from words in IO.lift(offer.Offered(State).Map(item => offer.Face(State, item).Name).Traverse(static word => ScriptValue.Word(word, LocalText.Value(word).Local)).As())
            from added in Listed(getter, name, words, None, index => IO.lift(Conversions.Required(offer.Offered(State).At(index)))
                .Bind(item => Changed(new Commit<TState>(name.English, state => offer.Apply(state, item)))))
            select added));

    private static Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>> Named(Command<TState> command, Func<GetBaseClass, LocalizeStringPair, IO<PromptOption<T>>> add)
        => (getter, _) => IO.lift(Worded(command.Key, command.Name.IfNone(command.Key.Identifier))).Bind(name => add(getter, name));
}
}
