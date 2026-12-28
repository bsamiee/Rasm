using System.Collections.Generic;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.Runtime;
using Rhino.UI;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record Prompt<T>(string Text) {
    public Option<PromptOptions<T>> Options { get; init; }
    public Accepts<T> Accepts { get; init; } = new();
    public bool TransparentCommands { get; init; } = true;

    public bool Bare => TransparentCommands && Options.IsNone && Accepts == new Accepts<T>();

    internal string Shown => LocalText.Of(Text).Local;

    private IO<T> Nothing => Accepts.Nothing.Map(static entry => entry.Then).IfNone(() => IO.fail<T>(Fault.Of(RhinoReason.Nothing, Text)));

    public abstract IO<T> Ask(RhinoDoc doc);

    public abstract Prompt<TOut> Bind<TOut>(Func<T, IO<TOut>> next);

    public IO<T> Answer(IO<T> work)
        => Accepts.Refused.Match(
            Some: refusal => work | @catch(static error => error.IsExpected && !error.IsCancellation && !error.EndsCommand, refusal),
            None: () => work);

    // --- [GETTERS]

    public IO<T> Run<TGetter>(RhinoDoc doc, Func<TGetter> create, Func<TGetter, Func<Error, IO<Unit>>, IO<GetResult>> get,
        Func<TGetter, Seq<(GetResult Result, IO<T> Then)>> answers) where TGetter : GetBaseClass
        => (from accepted in IO.lift(() => Conversions.Unique(Accepts.Rows.Strict(), static row => row.Result))
            from getter in use(create)
            from prompted in IO.lift(() => {
                getter.SetCommandPrompt(Shown);
                getter.EnableTransparentCommands(TransparentCommands);
                getter.AcceptCustomMessage(enable: true);
            })
            from enabled in accepted.IterM(row => row.Enable(getter, doc))
            from answer in (from options in Options.ToSeq().Bind(static held => held.Rows).MapM(add => add(getter, doc))
                            from result in PromptWake.Wait(doc, wake =>
                                Accepts.Changed.Traverse(changed => changed.Signal.Within(_ => wake.Changed, Delivery.Posted)).As()
                                    .Bind(_ => get(getter, wake.Fail)).Map(got => (Got: got, wake.Signalled)))
                            from routed in Accepts.Changed.Filter(_ => result is (GetResult.Timeout, true)).Match(
                                Some: static signal => signal.Then,
                                None: () => Routed(doc, getter, result.Got, answers, accepted, options))
                            select routed).Ensuring(IO.lift(getter.ClearCommandOptions))
            select answer).Bracket().OnMainThread;

    public IO<T> Run<TValue>(RhinoDoc doc, Func<string, IO<(Rhino.Commands.Result Result, TValue Value)>> get, Func<TValue, IO<T>> answered)
        => Answer(PromptWake.Wait(doc, _ => get(Shown)).Bind(got => got.Result switch {
            Rhino.Commands.Result.Nothing => Nothing,
            var ended => IO.lift(ended.ToFin(Text)).Bind(_ => answered(got.Value)),
        })).OnMainThread;

    private IO<T> Routed<TGetter>(RhinoDoc doc, TGetter getter, GetResult result, Func<TGetter, Seq<(GetResult Result, IO<T> Then)>> answers,
        Seq<AcceptedValue<T>> accepted, Seq<PromptOption<T>> options) where TGetter : GetBaseClass
        => result switch {
            GetResult.Cancel => IO.fail<T>(Errors.Cancelled),
            GetResult.ExitRhino => IO.fail<T>(Fault.Of(RhinoReason.Exited, Text)),
            GetResult.CustomMessage => Calls.Of(getter.CustomMessage).Bind(message => message is Error error ? IO.fail<T>(error)
                : Accepts.Message.Map(then => then(message)).IfNone(() => IO.fail<T>(Fault.Of(RhinoReason.Mismatched, message.GetType())))),
            GetResult.Option => Answer(Chosen(getter, options)),
            _ => (answers(getter).Find(answer => answer.Result == result).Map(static answer => answer.Then)
                    || accepted.Find(row => row.Result == result).Map(row => row.Read(getter, doc))).Match(
                Some: then => result is GetResult.Timeout ? then : Answer(then),
                None: () => result is GetResult.Nothing ? Nothing : IO.fail<T>(Fault.Of(RhinoReason.Declined, (Text, result)))),
        };

    private static IO<T> Chosen(GetBaseClass getter, Seq<PromptOption<T>> options)
        => from chosen in IO.lift(() => Conversions.Required(getter.Option()))
           from option in IO.lift(Conversions.Required(options.Find(held => held.Index == chosen.Index), subject: chosen.EnglishName))
           from value in option.Chosen(chosen)
           select value;
}

public sealed record Prompt<TAnswer, T>(string Text, Request<TAnswer> Request, Func<TAnswer, IO<T>> Answered) : Prompt<T>(Text) {
    public override IO<T> Ask(RhinoDoc doc) => Request.Ask(doc, this, Answered);

    public override Prompt<TOut> Bind<TOut>(Func<T, IO<TOut>> next)
        => new Prompt<TAnswer, TOut>(Text, Request, answer => Answered(answer).Bind(next)) {
            Options = Options.Map(held => held.Bind(next)), Accepts = Accepts.Bind(next), TransparentCommands = TransparentCommands,
        };
}

public abstract record Request<TAnswer> {
    public abstract IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<TAnswer, IO<T>> answered);
}

internal sealed record OptionRequest : Request<Unit> {
    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<Unit, IO<T>> answered)
        => prompt.Run(doc, static () => new GetOption(), static (getter, _) => IO.lift(getter.Get), static _ => []);
}

internal sealed record OpenedRequest<TAnswer>(Func<RhinoDoc, IO<Request<TAnswer>>> Open) : Request<TAnswer> {
    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<TAnswer, IO<T>> answered)
        => Open(doc).Bind(request => request.Ask(doc, prompt, answered)).Bracket();
}

public sealed record PromptOptions<T> {
    internal Seq<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Rows { get; init; }

    internal Option<PromptOptions<T>> After(Option<PromptOptions<T>> prior)
        => Rows.IsEmpty ? prior : Some(this with { Rows = prior.ToSeq().Bind(static held => held.Rows) + Rows });

    internal PromptOptions<TOut> Bind<TOut>(Func<T, IO<TOut>> next)
        => new() { Rows = Rows.Map<Func<GetBaseClass, RhinoDoc, IO<PromptOption<TOut>>>>(add => (getter, doc) => add(getter, doc).Map(option => option.Bind(next))) };
}

internal sealed record PromptOption<T>(int Index, Func<CommandLineOption, IO<T>> Chosen) {
    internal PromptOption<TOut> Bind<TOut>(Func<T, IO<TOut>> next) => new(Index, option => Chosen(option).Bind(next));
}

internal sealed class PromptWake(RhinoDoc doc) {
    private Action? _interrupt = doc.TimeoutActiveGet;
    private Option<Error> _failure;

    internal bool Signalled => _interrupt is null;

    internal IO<Unit> Changed => IO.lift(() => Interrupt(None));

    internal IO<Unit> Fail(Error error) => IO.lift(() => Interrupt(Some(error)));

    internal static IO<T> Wait<T>(RhinoDoc doc, Func<PromptWake, IO<T>> wait)
        => IO.env.Bind(scope => {
            PromptWake wake = new(doc);
            return IO.lift(() => scope.Token.Register(wake.Cancel)).Using(_ => IO.lift(() => wait(wake)).Flatten()
                .Bind(value => wake._failure.Match(Some: IO.fail<T>, None: () => IO.pure(value)))
                .Ensuring(IO.lift(() => ignore(Interlocked.Exchange(ref wake._interrupt, value: null)))));
        });

    private void Cancel() => ignore(MainLoop.Post(Fail(Errors.Cancelled)).RunSafe().IfFail(static error => Session.Failed(error)));

    private void Interrupt(Option<Error> reason)
        => Optional(Interlocked.Exchange(ref _interrupt, value: null)).Iter(end => {
            _failure = reason;
            end();
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Prompt {
    public static Prompt<TAnswer, TAnswer> Of<TAnswer>(string text, Request<TAnswer> request) => new(text, request, static answer => IO.pure(answer));

    public static Prompt<TAnswer, T> Of<TAnswer, T>(string text, Request<TAnswer> request, Func<TAnswer, IO<T>> answered) => new(text, request, answered);

    public static Prompt<T> Choose<T>(string text, IO<T> entered, Option<PromptOptions<T>> options = default)
        => new Prompt<Unit, T>(text, new OptionRequest(), _ => entered) {
            Options = options, Accepts = new() { Nothing = new NothingEntry<T>(None, entered) },
        };

    public static Prompt<T> Choose<T>(string text, Seq<T> items, Func<T, string> named)
        => Choose(text, IO.fail<T>(Errors.Cancelled), PromptOptions.Choose(items.Map(item => (named(item), new Func<RhinoDoc, IO<T>>(_ => IO.pure(item))))));

    internal static nint Pointer(GetBaseClass getter) => getter is GetPoint point ? Interop.NativeNonConstPointer(point) : BorrowedPointer(getter);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "NonConstPointer")]
    private static extern nint BorrowedPointer(GetBaseClass getter);
}

public static class Request {
    public static Request<TAnswer> Opened<TAnswer>(Func<RhinoDoc, IO<Request<TAnswer>>> open) => new OpenedRequest<TAnswer>(open);
}

public static class PromptOptions {
    private sealed record Lowering<TState, T>(Property<TState> Property, TState State, Func<Commit<TState>, IO<T>> Changed, Seq<TState> Targets)
        : IShapeReader<Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>>> where TState : notnull {
        public Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Read<TValue>() where TValue : notnull
            => Property is Property<TState, TValue> { Write.IsSome: true } typed ? Lowered(typed, State, Changed, Targets) : None;
    }

    private sealed record Listing<TState, T>(TState State, Func<Commit<TState>, IO<T>> Changed, Option<Func<IO<T>>> AfterOperation, Seq<TState> Targets)
        : CommandReader<TState, Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>>> where TState : notnull {
        [Description("A field names its choices in a prompt as it does in a panel")]
        private sealed record Fielded(Listing<TState, T> Owner) : FieldReader<TState, Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>>> {
            public override Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Read<TValue>(Field<TState, TValue> field)
                => field.Member.Write.Bind(_ => Lowered(field.Member with { Name = field.Name.IfNone(field.Member.Name) }, Owner.State, Owner.Changed, Owner.Targets,
                    value => field.Face(Owner.State, value).Name));

            public override Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Read<TItem>(Items<TState, TItem> items) => None;
        }

        internal Seq<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Rows(Row<TState> row)
            => (row switch {
                Command<TState> command => command.Read(this),
                Field<TState> field when field.Shown(State) => field.Read(new Fielded(this)),
                Field<TState> or Group<TState> or Display<TState> => None,
            }).ToSeq() + (row.Shown(State) ? row.Children.Bind(Rows) : []);

        internal Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Property(Property<TState> property)
            => property.Open(new Lowering<TState, T>(property, State, Changed, Targets));

        public override Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Read(Command<TState>.Change change)
            => Some(Labeled(change, (getter, name) => Plain(getter, name, None, hidden: !change.Shown(State), () => Changed(new Commit<TState>(name.English, change.Apply)))));

        public override Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Read(Command<TState>.Run effect)
            => Some(Labeled(effect, (getter, name) => Plain(getter, name, None, hidden: !effect.Shown(State),
                () => IO.lift(effect.Effect(State)).Bind(static run => run).Bind(_ => AfterOperation.Match(
                    Some: static resumed => resumed(), None: () => Changed(new Commit<TState>(name.English, static state => state)))))));

        public override Option<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>> Read<TItem>(Command<TState>.Choose<TItem> offer)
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
            => (getter, _) => IO.lift(command.Name.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState))).Bind(ScriptWord.OptionName)).Bind(name => add(getter, name));
    }

    // --- [LOWERING]

    public static PromptOptions<T> Choose<T>(string name, Func<RhinoDoc, IO<T>> chosen)
        => new() { Rows = [(getter, doc) => IO.lift(ScriptWord.OptionName(name)).Bind(word => Plain(getter, word, None, hidden: false, () => chosen(doc)))] };

    public static PromptOptions<T> Choose<T>(Seq<(string Name, Func<RhinoDoc, IO<T>> Chosen)> choices)
        => new() { Rows = Words(choices.Map(static choice => choice.Name)).Zip(choices, static (word, choice) => Choose(word, choice.Chosen).Rows).Bind(identity).Strict() };

    public static PromptOptions<T> Of<TState, T>(Seq<Property<TState>> properties, TState state, Func<Commit<TState>, IO<T>> changed,
        Seq<Row<TState>> rows = default, Option<Func<IO<T>>> afterOperation = default, Seq<TState> targets = default)
        where TState : notnull {
        Listing<TState, T> listing = new(state, changed, afterOperation, targets);
        return new() { Rows = (properties.Choose(listing.Property) + rows.Bind(listing.Rows)).Strict() };
    }

    internal static PromptOptions<T> Choices<TValue, T>(string prompt, Seq<TValue> items, Option<TValue> current, Func<TValue, IO<T>> chosen) where TValue : notnull
        => items.Traverse(static item => ScriptWord.OptionName(NameOf(item)).Map(name => (Item: item, Name: name))).As().Match(
            Succ: options => new PromptOptions<T> {
                Rows = options.Map<Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>>>(entry =>
                    (getter, _) => Plain(getter, entry.Name, None, hidden: false, () => chosen(entry.Item))),
            },
            Fail: _ => new PromptOptions<T> {
                Rows = [(getter, _) => IO.lift(ScriptWord.OptionName(prompt)).Bind(name => ListedValues(getter, name, items, current, chosen))],
            });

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
        Property<TState, TValue> property, TState state, Func<Commit<TState>, IO<T>> changed, Seq<TState> targets, Func<TValue, string>? named = null)
        where TState : notnull where TValue : notnull {
        Option<TValue> current = property.Read(state);
        Domain<TValue> domain = property.Domain(state);
        return (property, current, domain, StateShape.Of<TValue>()) switch {
            (Property<TState, Point3d> point, Option<Point3d> start, _, _) => Some(Row(property, current, (getter, doc, name) =>
                Plain(getter, name, None, hidden: false, () => Prompt.Of(point.Name, new PointRequest { Default = start }).Ask(doc)
                    .Bind(pick => Committed(point, state, pick.Point, doc, changed))))),
            (Property<TState, System.Drawing.Color> color, Option<System.Drawing.Color> start, _, _) => Some(Row(property, current, (getter, doc, name) =>
                use(() => new OptionColor(Conversions.Unset(start), allowAlpha: true)).Bind(holder =>
                    IO.lift(() => Indexed(name, getter.AddOptionColor(name, ref holder)))
                        .Map(index => new PromptOption<T>(index, _ => IO.lift(() => holder.CurrentValue)
                            .Bind(value => Committed(color, state, value, doc, changed))))))),
            (Property<TState, Unicolour> color, _, not Domain<Unicolour>.Offered, _) =>
                Lowered(color.Mapped(static held => RhinoTheme.ToColor(held), static (System.Drawing.Color picked) => RhinoTheme.ToUnicolour(picked)), state, changed, targets),
            (Property<TState, string> text, Option<string> start, Domain<string>.Text, _) => Some(Row(property, current, (getter, doc, name) =>
                use(() => new OptionString(Conversions.Unset(start))).Bind(holder =>
                    IO.lift(() => Indexed(name, getter.AddOptionString(name, ref holder)))
                        .Map(index => new PromptOption<T>(index, _ => IO.lift(() => holder.CurrentValue)
                            .Bind(value => IO.lift(text.Domain(state).Entered(value, text.Name)))
                            .Bind(value => Committed(text, state, value, doc, changed))))))),
            (_, _, not Domain<TValue>.Offered, StateShape.Sequence or StateShape.Mapping or StateShape.Maybe or StateShape.Record) => None,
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
                    IO.lift(Valued(Named([only], named)[0])).Bind(word => Plain(getter, name, Some(word.Local), hidden: false, () => Committed(property, state, only, doc, changed))))),
                [var cleared, var set] => Some(Row(property, current, (getter, doc, name) =>
                    Toggled(getter, name, (Cleared: cleared, Set: set), current.Exists(held => held.Equals(set)), value => Committed(property, state, value, doc, changed), named))),
                var items => Some(Row(property, current, (getter, doc, name) => ListedValues(getter, name, items, current, item => Committed(property, state, item, doc, changed), named))),
            },
        };
    }

    private static Func<GetBaseClass, RhinoDoc, IO<PromptOption<T>>> Row<TState, TValue, T>(
        Property<TState, TValue> property, Option<TValue> current, Func<GetBaseClass, RhinoDoc, LocalizeStringPair, IO<PromptOption<T>>> add)
        where TState : notnull where TValue : notnull
        => (getter, doc) =>
            from name in IO.lift(ScriptWord.OptionName(property))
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
        GetBaseClass getter, LocalizeStringPair name, (TValue Cleared, TValue Set) values, bool current, Func<TValue, IO<T>> chosen, Func<TValue, string>? named)
        where TValue : notnull
        => IO.lift(Named([values.Cleared, values.Set], named).Traverse(static word => Valued(word)).As())
            .Bind(words => use(() => new OptionToggle(current, words[0], words[1])))
            .Bind(holder => IO.lift(() => Indexed(name, getter.AddOptionToggle(name, ref holder)))
                .Map(index => new PromptOption<T>(index, _ => IO.lift(() => holder.CurrentValue).Bind(flag => chosen(flag ? values.Set : values.Cleared)))));

    private static IO<PromptOption<T>> ListedValues<TValue, T>(GetBaseClass getter, LocalizeStringPair name, Seq<TValue> items, Option<TValue> current, Func<TValue, IO<T>> chosen,
        Func<TValue, string>? named = null) where TValue : notnull
        => from words in IO.lift(Named(items, named).Traverse(static word => Valued(word)).As())
           let at = current.Bind(held => items.Map(static (item, index) => (Item: item, Index: index)).Find(row => row.Item.Equals(held)).Map(static row => row.Index))
           from option in Listed(getter, name, words, at, index => IO.lift(Conversions.Required(items.At(index))).Bind(chosen))
           select option;

    private static IO<PromptOption<T>> Listed<T>(GetBaseClass getter, LocalizeStringPair name, Seq<LocalizeStringPair> words, Option<int> current, Func<int, IO<T>> chosen)
        => IO.lift(() => Indexed(name, getter.AddOptionList(name, words, current.IfNone(0))))
            .Map(index => new PromptOption<T>(index, option => chosen(option.CurrentListOptionIndex)));

    private static IO<PromptOption<T>> Plain<T>(GetBaseClass getter, LocalizeStringPair name, Option<string> shown, bool hidden, Func<IO<T>> chosen)
        => IO.lift(() => Indexed(name, getter.AddOption(name, shown.Filter(CommandLineOption.IsValidOptionValueName)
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
                .Bind(holder => IO.lift(() => Indexed(name, getter.AddOptionInteger(name, ref holder)))
                    .Map(index => new PromptOption<T>(index, _ => IO.lift(() => scale.Notation.Based(holder.CurrentValue, length)).Bind(chosen)))),
            _ => use(() => low.IsNone && high.IsNone ? new OptionDouble(seed) : new OptionDouble(seed, Conversions.Unset(low), Conversions.Unset(high)))
                .Bind(holder => IO.lift(() => Indexed(name, getter.AddOptionDouble(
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
               return HostNative.rhino_number_option_add((CRhinoGet*)Prompt.Pointer(getter), &option, added);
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

    private static Fin<int> Indexed(LocalizeStringPair name, int index) => Fault.Unless(index > 0, RhinoReason.Declined, name.English).Map(_ => index);

    // --- [WORDS]

    private static Seq<string> Words(Seq<string> names) {
        Seq<Option<string>> words = names.Map(static name => ScriptWord.OptionName(name).ToOption().Map(static word => word.English)).Strict();
        return names.Map((name, index) => words[index].Exists(word => words.Count(other => other.Exists(held => string.Equals(held, word, StringComparison.OrdinalIgnoreCase))) is 1)
            ? name : string.Create(CultureInfo.InvariantCulture, $"Item{index + 1}_{name}")).Strict();
    }

    [Description("The script word of each choice where it has one of its own, and the label it goes by where not")]
    private static Seq<string> Named<TValue>(Seq<TValue> items, Func<TValue, string>? named) where TValue : notnull {
        Seq<Option<string>> words = items.Map(static item => ScriptValue.Of(item).Word).Strict();
        return items.Map((item, index) => words[index].Filter(word => words.Count(other => other == Some(word)) is 1)
            .IfNone(() => named?.Invoke(item) ?? Item.Named(unit, item).Name)).Strict();
    }

    internal static Fin<LocalizeStringPair> Worded<TValue>(TValue value) where TValue : notnull => Valued(NameOf(value));

    private static string NameOf<TValue>(TValue value) where TValue : notnull
        => ScriptValue.Of(value).Word.IfNone(() => Item.Named(unit, value).Name);

    private static Fin<LocalizeStringPair> Valued(string word) => ScriptWord.OptionValue(word, LocalText.Value(word).Local);
}
