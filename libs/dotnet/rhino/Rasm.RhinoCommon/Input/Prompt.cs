using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Interfaces;
using Rhino;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.Runtime;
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

internal sealed record Route<T>(GetResult Result, IO<T> Then);

internal sealed record Asked<T>(string Text, Option<PromptOptions<T>> Options, Accepts<T> Accepts, bool TransparentCommands) {

    // --- [TEXT]

    public string Shown => LocalText.Of(Text).Local;

    public bool Bare => TransparentCommands && Options.IsNone && Accepts == new Accepts<T>();

    // --- [RUNS]

    public IO<T> Run<TGetter>(RhinoDoc doc, Func<TGetter> create, Func<TGetter, PromptWake, IO<GetResult>> get, Func<TGetter, Seq<Route<T>>> own)
        where TGetter : GetBaseClass
        => (from values in IO.lift(() => Conversions.Unique(Accepts.Values.Strict(), static value => value.Result))
            from getter in use(create)
            from wake in IO.lift(static () => new PromptWake())
            from prompted in IO.lift(() => getter.SetCommandPrompt(Shown))
            from transparent in IO.lift(() => getter.EnableTransparentCommands(TransparentCommands))
            let accepted = Routes(getter, doc, wake, values).Strict()
            from enabled in accepted.MapM(static route => route.Enable)
            from options in Options.ToSeq().Bind(static held => held.Rows).MapM(add => add(getter, doc))
            from result in Waiting(getter, wake, get)
            from answer in Routed(getter, result, wake, own, accepted.Map(static route => route.Route), options)
            select answer).Bracket().OnMainThread;

    public IO<T> Closed<TValue>(IO<(Rhino.Commands.Result Result, TValue Value)> get, Func<TValue, IO<T>> answered)
        => Refused(get.Bind(got => got.Result switch {
            Rhino.Commands.Result.Nothing => Nothing,
            var ended => IO.lift(ended.ToFin(Text)).Bind(_ => answered(got.Value)),
        })).Bracket().OnMainThread;

    internal Asked<TOut> Bind<TOut>(Func<T, IO<TOut>> next) => new(Text, Options.Map(held => held.Bind(next)), Accepts.Bind(next), TransparentCommands);

    // --- [ROUTES]

    private IO<T> Nothing => Accepts.Nothing.Map(static entry => entry.Then).IfNone(() => IO.fail<T>(Fault.Of(RhinoReason.Nothing, Text)));

    internal IO<T> Refused(IO<T> answer)
        => Accepts.Refused.Match(
            Some: refusal => answer | @catch(static error => error.IsExpected && !error.IsCancellation && !error.EndsCommand, refusal),
            None: () => answer);

    private IO<GetResult> Waiting<TGetter>(TGetter getter, PromptWake wake, Func<TGetter, PromptWake, IO<GetResult>> get)
        => Accepts.Changed.Traverse(changed => changed.Signal.Within(_ => wake.Changed)).As().Bind(_ => get(getter, wake)).Bracket();

    private Seq<(Route<T> Route, IO<Unit> Enable)> Routes(GetBaseClass getter, RhinoDoc doc, PromptWake wake, Seq<AcceptedValue<T>> values)
        => Seq(
                Accepts.Nothing.Map(nothing => (new Route<T>(GetResult.Nothing, nothing.Then), IO.lift(() => {
                    getter.AcceptNothing(enable: true);
                    return nothing.Shown.Iter(shown => getter.SetCommandPromptDefault(LocalText.Of(shown).Local));
                }))),
                Accepts.Undo.Map(then => (new Route<T>(GetResult.Undo, then), IO.lift(() => getter.AcceptUndo(enable: true)))),
                Accepts.Timeout.Map(timeout => (new Route<T>(GetResult.Timeout, timeout.Then),
                    IO.lift(Conversions.Whole(timeout.Wait, NodaTime.Duration.FromMilliseconds(1))).Bind(milliseconds => IO.lift(() => getter.SetWaitDuration(milliseconds))))))
            .Somes()
            + values.Map(value => (new Route<T>(value.Result, value.Read(getter, doc)), value.Enable(getter, doc)))
            + Seq((new Route<T>(GetResult.CustomMessage, wake.Answer(getter, Accepts)), IO.lift(() => getter.AcceptCustomMessage(enable: true))));

    private IO<T> Routed<TGetter>(TGetter getter, GetResult result, PromptWake wake, Func<TGetter, Seq<Route<T>>> own, Seq<Route<T>> accepted, Seq<PromptOption<T>> options)
        where TGetter : GetBaseClass
        => wake.Failure.Match(Some: IO.fail<T>, None: () => result switch {
            GetResult.Cancel => IO.fail<T>(Errors.Cancelled),
            GetResult.ExitRhino => IO.fail<T>(Fault.Of(RhinoReason.Exited, Text)),
            GetResult.Option => Refused(Chosen(getter, options)),
            _ => Routed(result, own(getter).Find(route => route.Result == result) || accepted.Find(route => route.Result == result)),
        });

    private IO<T> Routed(GetResult result, Option<Route<T>> route)
        => route.Match(
            Some: found => result is GetResult.CustomMessage or GetResult.Timeout ? found.Then : Refused(found.Then),
            None: () => result is GetResult.Nothing ? Nothing : IO.fail<T>(Fault.Of(RhinoReason.Declined, (Text, result))));

    private static IO<T> Chosen(GetBaseClass getter, Seq<PromptOption<T>> options)
        => from chosen in IO.lift(() => Conversions.Required(getter.Option()))
           from option in IO.lift(Conversions.Required(options.Find(held => held.Index == chosen.Index), subject: chosen.EnglishName))
           from value in option.Chosen(chosen)
           select value;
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
        => Calls.Of(getter.CustomMessage).Bind(message => message switch {
            Error error => IO.fail<T>(error),
            var other when ReferenceEquals(other, this) => accepts.Changed.Map(static changed => changed.Then)
                .IfNone(() => IO.fail<T>(Fault.Of(RhinoReason.Mismatched, typeof(PromptWake)))),
            var other => accepts.Message.Map(then => then(other)).IfNone(() => IO.fail<T>(Fault.Of(RhinoReason.Mismatched, other.GetType()))),
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Prompt {
    public static Prompt<TAnswer, TAnswer> Of<TAnswer>(string text, Request<TAnswer> request) => new(text, request, static answer => IO.pure(answer));

    public static Prompt<TAnswer, T> Of<TAnswer, T>(string text, Request<TAnswer> request, Func<TAnswer, IO<T>> answered) => new(text, request, answered);

    internal static nint Pointer(GetBaseClass getter) => getter is GetPoint point ? Interop.NativeNonConstPointer(point) : BorrowedPointer(getter);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "NonConstPointer")]
    private static extern nint BorrowedPointer(GetBaseClass getter);
}

public static class PromptOptions {

    // --- [LOWERING]

    public static PromptOptions<T> Choose<T>(string name, Func<RhinoDoc, IO<T>> chosen)
        => new() { Rows = [(getter, doc) => IO.lift(Named(name)).Bind(word => Plain(getter, word, None, hidden: false, () => chosen(doc)))] };

    public static PromptOptions<T> Choose<T>(Seq<(string Name, Func<RhinoDoc, IO<T>> Chosen)> choices)
        => new() { Rows = choices.Bind(static choice => Choose(choice.Name, choice.Chosen).Rows).Strict() };

    public static PromptOptions<T> Of<TState, T>(Seq<Property<TState>> properties, TState state, Func<Commit<TState>, IO<T>> changed,
        Seq<Command<TState>> commands = default, Option<Func<IO<T>>> afterOperation = default, Seq<TState> targets = default)
        where TState : notnull
        => new() {
            Rows = (properties.Choose(property => property.Open(new Lowering<TState, T>(property, state, changed, targets)))
                + commands.Choose(command => command.Read(new Commanding<TState, T>(state, changed, afterOperation)))).Strict(),
        };

    internal static Seq<TValue> Offered<TValue>(Domain<TValue> domain) where TValue : notnull
        => domain switch {
            Domain<TValue>.Offered { Items: var items } => items,
            Domain<TValue>.Any => (StateShape.Of<TValue>() switch {
                StateShape.Choice { Items: var items } => items.Map(static item => item.Item),
                StateShape.Cases { Instances: var instances } => instances,
                StateShape.Value { Type: var type } when type == typeof(bool) => [false, true],
                StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => [],
            }).Choose(static item => item is TValue held ? Some(held) : None),
            Domain<TValue>.Measured or Domain<TValue>.Text or Domain<TValue>.File => [],
        };

    private static Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Lowered<TState, TValue, T>(
        Property<TState, TValue> property, TState state, Func<Commit<TState>, IO<T>> changed, Seq<TState> targets)
        where TState : notnull where TValue : notnull {
        Option<TValue> current = property.Read(state);
        Domain<TValue> domain = property.Domain(state);
        return (property, current, domain, StateShape.Of<TValue>()) switch {
            (Property<TState, Point3d> point, Option<Point3d> start, _, _) => Some(Row(property, current, (getter, doc, name) =>
                Plain(getter, name, None, hidden: false, () => Prompt.Of(point.Name, new PointRequest { Default = start }).Ask(doc)
                    .Bind(pick => Committed(point, state, pick.Point, doc, changed))))),
            (Property<TState, System.Drawing.Color> color, Option<System.Drawing.Color> start, _, _) => Some(Row(property, current, (getter, doc, name) =>
                use(() => new OptionColor(Conversions.Unset(start))).Bind(holder =>
                    IO.lift(() => Indexed(getter.AddOptionColor(name, ref holder)))
                        .Map(index => new PromptOption<T>(index, _ => IO.lift(() => holder.CurrentValue)
                            .Bind(value => Committed(color, state, value, doc, changed))))))),
            (Property<TState, string> text, Option<string> start, Domain<string>.Text, _) => Some(Row(property, current, (getter, doc, name) =>
                use(() => new OptionString(Conversions.Unset(start))).Bind(holder =>
                    IO.lift(() => Indexed(getter.AddOptionString(name, ref holder)))
                        .Map(index => new PromptOption<T>(index, _ => IO.lift(() => holder.CurrentValue)
                            .Bind(value => Committed(text, state, value, doc, changed))))))),
            (_, _, _, StateShape.Sequence or StateShape.Mapping or StateShape.Maybe or StateShape.Record) => None,
            (_, _, Domain<TValue>.Measured { Scale: var scale }, _) => Some(Row(property, current, (getter, doc, name) =>
                from space in IO.lift(() => Viewports.SpaceIn((Optional(getter.View()) || Optional(doc.Views.ActiveView)).Map(static view => view.ActiveViewport)))
                from units in DocumentUnits.Read(doc, space)
                let offered = targets.Count > 1 ? scale.Within(double.NegativeInfinity, double.PositiveInfinity) : scale
                from option in Numbered(getter, name, offered, current, units.Length, number => IO.lift(() => domain.Decoded(current, number))
                    .Bind(value => Committed(property, state, value, doc, changed, space, targets)))
                select option)),
            (_, _, Domain<TValue>.Text or Domain<TValue>.File, _) => Some(Row(property, current, (getter, doc, name) =>
                Plain(getter, name, property.In(new Snapshot<TState>(Seq(state), static (_, _) => unitIO) { Format = RhinoQuantities.Of(doc) }).Text,
                    hidden: false,
                    () => Prompt.Of(property.Name, new ValueRequest<TValue>(domain) { Default = current }).Ask(doc)
                        .Bind(entered => Committed(property, state, entered.Value, doc, changed))))),
            _ => Offered(domain) switch {
                [] => None,
                [var only] when current.Exists(held => held.Equals(only)) => None,
                [var only] => Some(Row(property, current, (getter, doc, name) =>
                    IO.lift(Worded(only)).Bind(word => Plain(getter, name, Some(word.Local), hidden: false, () => Committed(property, state, only, doc, changed))))),
                [var cleared, var set] => Some(Row(property, current, (getter, doc, name) =>
                    Toggled(getter, name, (Cleared: cleared, Set: set), current.Exists(held => held.Equals(set)), value => Committed(property, state, value, doc, changed)))),
                var items => Some(Row(property, current, (getter, doc, name) => IO.lift(items.Traverse(static item => Worded(item)).As())
                    .Bind(words => Listed(getter, name, words, current.Bind(held => Placed(items, held)), index =>
                        IO.lift(Conversions.Required(items.At(index))).Bind(item => Committed(property, state, item, doc, changed)))))),
            },
        };
    }

    private static Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>> Row<TState, TValue, T>(
        Property<TState, TValue> property, Option<TValue> current, Func<GetBaseClass, RhinoDoc, LocalizeStringPair, IO<PromptOption<T>>> add)
        where TState : notnull where TValue : notnull
        => (getter, doc) =>
            from name in IO.lift(Named(ScriptValue.OptionName(property)))
            from option in add(getter, doc, name)
            from varied in IO.lift(() => getter.SetOptionVaries(option.Index, current.IsNone))
            select option;

    private static IO<T> Committed<TState, TValue, T>(
        Property<TState, TValue> property, TState state, TValue value, RhinoDoc doc, Func<Commit<TState>, IO<T>> changed, Option<Space> space = default,
        Seq<TState> targets = default)
        where TState : notnull where TValue : notnull {
        Seq<TState> offered = targets.Filter(target => property.Read(target).IsSome).Strict();
        Fin<TState> Write(TState target) => offered.Count > 1
            ? property.Read(target).IsSome ? property.Written(target, value, offered, EditPhase.Commit) : target
            : property.Written(target, value);
        return from format in IO.lift(() => RhinoQuantities.Of(doc, space))
               from next in IO.lift(() => Write(state)
                   .BindFail(error => property.Domain(state).Admitted(value, format).Match<Fin<TState>>(Succ: _ => error, Fail: static refusal => refusal)))
               let stop = offered.Count(target => property.Domain(target).Nearest(value).Refusal.IsSome)
               let said = stop is 0 ? property.Said(next, format)
                   : string.Create(format.Culture, $"{property.Name} {property.Domain(state).Written(format, value)} · {stop} of {offered.Count} stopped at their limits")
               from committed in changed(new Commit<TState>(said, target => EqualityComparer<TState>.Default.Equals(target, state) ? next : Write(target)))
               select committed;
    }

    // --- [HOLDERS]

    private static IO<PromptOption<T>> Toggled<TValue, T>(
        GetBaseClass getter, LocalizeStringPair name, (TValue Cleared, TValue Set) values, bool current, Func<TValue, IO<T>> chosen) where TValue : notnull
        => IO.lift((Worded(values.Cleared), Worded(values.Set)).Apply(static (no, yes) => (No: no, Yes: yes)).As())
            .Bind(words => use(() => new OptionToggle(current, words.No, words.Yes)))
            .Bind(holder => IO.lift(() => Indexed(getter.AddOptionToggle(name, ref holder)))
                .Map(index => new PromptOption<T>(index, _ => IO.lift(() => holder.CurrentValue).Bind(flag => chosen(flag ? values.Set : values.Cleared)))));

    private static Option<int> Placed<TValue>(Seq<TValue> items, TValue held) where TValue : notnull
        => items.Map(static (item, index) => (Item: item, Index: index)).Find(row => row.Item.Equals(held)).Map(static row => row.Index);

    private static IO<PromptOption<T>> Listed<T>(GetBaseClass getter, LocalizeStringPair name, Seq<LocalizeStringPair> words, Option<int> current, Func<int, IO<T>> chosen)
        => IO.lift(() => Indexed(getter.AddOptionList(name, words, current.IfNone(0))))
            .Map(index => new PromptOption<T>(index, option => chosen(option.CurrentListOptionIndex)));

    internal static IO<PromptOption<T>> Plain<T>(GetBaseClass getter, LocalizeStringPair name, Option<string> shown, bool hidden, Func<IO<T>> chosen)
        => IO.lift(() => Indexed(getter.AddOption(name, shown.Filter(CommandLineOption.IsValidOptionValueName)
            .Map(static text => new LocalizeStringPair(text, text)).ValueUnsafe(), hidden)))
            .Map(index => new PromptOption<T>(index, _ => chosen()));

    private static IO<PromptOption<T>> Numbered<TValue, T>(
        GetBaseClass getter, LocalizeStringPair name, Scale scale, Option<TValue> current, LengthUnit length, Func<double, IO<T>> chosen) where TValue : notnull {
        double seed = scale.Notation.Shown(current.Bind(Domain.Number).IfNone(0d), length);
        Option<double> low = Bounded(scale, scale.Low, length);
        Option<double> high = Bounded(scale, scale.High, length);
        return (Native.Available, scale.Notation.Format, FitsInteger<TValue>(scale)) switch {
            (true, not rhino_number_format.general, false) => Measured(getter, name, scale, seed, low, high, length, chosen),
            (_, _, true) => use(() => new OptionInteger(
                    int.CreateSaturating(double.Round(seed, MidpointRounding.ToEven)),
                    low.Map(static lower => int.CreateSaturating(double.Ceiling(lower))).IfNone(int.MinValue),
                    high.Map(static upper => int.CreateSaturating(double.Floor(upper))).IfNone(int.MaxValue)))
                .Bind(holder => IO.lift(() => Indexed(getter.AddOptionInteger(name, ref holder)))
                    .Map(index => new PromptOption<T>(index, _ => IO.lift(() => scale.Notation.Based(holder.CurrentValue, length)).Bind(chosen)))),
            _ => use(() => low.IsNone && high.IsNone ? new OptionDouble(seed) : new OptionDouble(seed, Conversions.Unset(low), Conversions.Unset(high)))
                .Bind(holder => IO.lift(() => Indexed(getter.AddOptionDouble(
                        name, ref holder, scale.Notation.Symbol(length).Map(symbol => string.Create(LocalText.Culture, $"{name.Local} ({symbol})")).ValueUnsafe())))
                    .Map(index => new PromptOption<T>(index, _ => IO.lift(() => scale.Notation.Based(holder.CurrentValue, length)).Bind(chosen)))),
        };
    }

    private static unsafe IO<PromptOption<T>> Measured<T>(
        GetBaseClass getter, LocalizeStringPair name, Scale scale, double seed, Option<double> low, Option<double> high, LengthUnit length, Func<double, IO<T>> chosen)
        => from value in IO.lift(() => GC.AllocateArray<double>(1, pinned: true))
           from seeded in IO.lift(() => value[0] = seed)
           from index in IO.lift(Native.Value<int>(name.English, added => Native.Sent(name.English, english => Native.Sent(name.Local, localized => {
               rhino_number_option option = new() {
                   english = english,
                   localized = localized,
                   value = (double*)Marshal.UnsafeAddrOfPinnedArrayElement(value, 0),
                   range = new Interval(Conversions.Unset(low), Conversions.Unset(high)),
                   format = scale.Notation.Format,
               };
               return HostNative.rhino_number_option_add((void*)Prompt.Pointer(getter), &option, added);
           })), getter, value))
           select new PromptOption<T>(index, _ => IO.lift(() => scale.Notation.Based(value[0], length)).Bind(chosen));

    internal static bool Integral<TValue>() => !typeof(TValue).IsEnum && Type.GetTypeCode(typeof(TValue)) is >= TypeCode.SByte and <= TypeCode.UInt64;

    internal static bool FitsInteger<TValue>(Scale scale)
        => scale.Notation is Notation.Number
           && !typeof(TValue).IsEnum && Type.GetTypeCode(typeof(TValue)) is TypeCode.SByte or TypeCode.Byte or TypeCode.Int16 or TypeCode.UInt16 or TypeCode.Int32;

    internal static Option<double> Bounded(Scale scale, Limit end, LengthUnit length)
        => Conversions.Present(end.At)
            .Filter(_ => end.Refusal.IsNone && !scale.Signed && scale.Curve is not ScaleCurve.Periodic)
            .Bind(value => Conversions.Present(scale.Notation.Shown(value, length)));

    // --- [WORDS]

    internal static Fin<LocalizeStringPair> Worded<TValue>(TValue value) where TValue : notnull
        => Valued(ScriptValue.Of(value) switch {
            ScriptValue.Named { Value: var word } => word,
            ScriptValue.Case { Type: var type } => type.Name,
            ScriptValue.Quoted or ScriptValue.Number => Item.Named(unit, value).Name,
        });

    private static Fin<LocalizeStringPair> Valued(string word) => ScriptValue.Word(word, LocalText.Value(word).Local);

    private static Fin<LocalizeStringPair> Named(string english) => ScriptValue.Word(english, LocalText.Option(english).Local);

    private static Fin<int> Indexed(int index) => Fault.Unless(index > 0, RhinoReason.Declined, index).Map(_ => index);

    // --- [READERS]

    private sealed record Lowering<TState, T>(Property<TState> Property, TState State, Func<Commit<TState>, IO<T>> Changed, Seq<TState> Targets)
        : IShapeReader<Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>>> where TState : notnull {
        public Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Read<TValue>() where TValue : notnull
            => Property is Property<TState, TValue> { Write.IsSome: true } typed ? Lowered(typed, State, Changed, Targets) : None;
    }

    private sealed record Commanding<TState, T>(TState State, Func<Commit<TState>, IO<T>> Changed, Option<Func<IO<T>>> AfterOperation)
        : CommandReader<TState, Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>>> where TState : notnull {
        public override Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Read(Update<TState> change)
            => Some(Labeled(change, (getter, name) => Plain(getter, name, None, hidden: !change.Shown(State), () => Changed(new Commit<TState>(name.English, change.Apply)))));

        public override Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Read(Operation<TState> effect)
            => Some(Labeled(effect, (getter, name) => Plain(getter, name, None, hidden: !effect.Shown(State),
                () => IO.lift(effect.Effect(State)).Bind(static run => run).Bind(_ => AfterOperation.Match(
                    Some: static resumed => resumed(), None: () => Changed(new Commit<TState>(name.English, static state => state)))))));

        public override Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Read<TItem>(Offer<TState, TItem> offer)
            => (offer.Shown(State), offer.Offered(State)) switch {
                (false, _) or (_, []) => None,
                (true, [var item]) => Some(Labeled(offer, (getter, name) =>
                    Plain(getter, name, Some(offer.Face(State, item).Name), hidden: false,
                        () => Changed(new Commit<TState>(name.English, state => offer.Apply(state, item)))))),
                (true, var items) => Some(Labeled(offer, (getter, name) => IO.lift(items.Map(item => offer.Face(State, item).Name).Traverse(static word => Valued(word)).As())
                    .Bind(words => Listed(getter, name, words, None, index =>
                        IO.lift(Conversions.Required(items.At(index))).Bind(item => Changed(new Commit<TState>(name.English, state => offer.Apply(state, item)))))))),
            };

        private static Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>> Labeled(Command<TState> command, Func<GetBaseClass, LocalizeStringPair, IO<PromptOption<T>>> add)
            => (getter, _) => IO.lift(command.Name.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState))).Bind(Named)).Bind(name => add(getter, name));
    }
}
