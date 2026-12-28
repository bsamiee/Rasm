using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.Units;
using Rhino;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.UI;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.PlugIns.Input;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PromptOptions {
    private static readonly ConditionalWeakTable<GetBaseClass, Dictionary<string, LocalizeStringPair>> s_shown = [];

    private sealed record Lowering<TState, T>(Property<TState> Property, TState State, Func<Commit<TState>, IO<T>> Changed, Seq<TState> Targets)
        : IShapeReader<Option<PromptRoute<T>>> where TState : notnull {
        public Option<PromptRoute<T>> Read<TValue>() where TValue : notnull
            => Property is Property<TState, TValue> { Write.IsSome: true } typed ? Lowered(typed, State, Changed, Targets) : None;
    }

    private sealed record Listing<TState, T>(TState State, Func<Commit<TState>, IO<T>> Changed, Option<Func<IO<T>>> AfterOperation, Seq<TState> Targets)
        : CommandReader<TState, Option<PromptRoute<T>>> where TState : notnull {
        [Description("A field names its choices in a prompt as it does in a panel")]
        private sealed record Fielded(Listing<TState, T> Owner) : FieldReader<TState, Option<PromptRoute<T>>> {
            public override Option<PromptRoute<T>> Read<TValue>(Field<TState, TValue> field)
                => field.Member.Write.Bind(_ => Lowered(field.Member with { Name = field.Name.IfNone(field.Member.Name) }, Owner.State, Owner.Changed, Owner.Targets,
                    value => field.Face(Owner.State, value).Name));

            [Description("A list whose items do something once chosen asks for the name of one")]
            public override Option<PromptRoute<T>> Read<TItem>(Items<TState, TItem> items)
                => from activate in items.Activated
                   from resumed in Owner.AfterOperation
                   from listed in items.Member.Read(Owner.State)
                   where !listed.IsEmpty
                   let name = items.Name.IfNone(items.Member.Name)
                   select Worked<T>(name, (getter, doc, word) => Plain(getter, word, None, hidden: false, () => Prompt.Of(name, new ValueRequest<string>(new Domain<string>.Text(new TextRules()))).Ask(doc)
                       .Bind(typed => IO.lift(listed.Find(item => string.Equals(items.Face(Owner.State, item).Name, typed.Trim(), StringComparison.CurrentCultureIgnoreCase)).ToFin(Fault.Of(RhinoReason.Missing, typed))))
                       .Bind(item => activate(Owner.State, item)).Bind(_ => resumed())));
        }

        internal Seq<PromptRoute<T>> Rows(Row<TState> row)
            => (row switch {
                Command<TState> command => command.Read(this),
                Field<TState> field when field.Shown(State) => field.Read(new Fielded(this)),
                Field<TState> or Group<TState> or Display<TState> => None,
            }).ToSeq() + (row.Shown(State) ? row.Children.Bind(Rows) : []);

        internal Option<PromptRoute<T>> Property(Property<TState> property) => property.Open(new Lowering<TState, T>(property, State, Changed, Targets));

        public override Option<PromptRoute<T>> Read(Command<TState>.Change change)
            => Some(Labeled(change, (getter, name) => Plain(getter, name, None, hidden: !change.Shown(State), () => Changed(new Commit<TState>(name.English, change.Apply)))));

        public override Option<PromptRoute<T>> Read(Command<TState>.Run effect)
            => Some(Labeled(effect, (getter, name) => Plain(getter, name, None, hidden: !effect.Shown(State),
                () => IO.lift(effect.Effect(State)).Bind(static run => run).Bind(_ => AfterOperation.Match(
                    Some: static resumed => resumed(), None: () => Changed(new Commit<TState>(name.English, static state => state)))))));

        public override Option<PromptRoute<T>> Read<TItem>(Command<TState>.Choose<TItem> offer)
            => (offer.Shown(State), offer.Offered(State)) switch {
                (false, _) or (_, []) => None,
                (true, [var item]) => Some(Labeled(offer, (getter, name) =>
                    Plain(getter, name, Some(offer.Face(State, item).Name), hidden: false,
                        () => Changed(new Commit<TState>(name.English, state => offer.Apply(state, item)))))),
                (true, var items) => Some(Labeled(offer, (getter, name) => IO.lift(Valued(items.Map(item => offer.Face(State, item).Name).Map(static named => (named, Seq(named)))))
                    .Bind(words => Listed(getter, name, words, None, index =>
                        IO.lift(Conversions.Required(items.At(index))).Bind(item => Changed(new Commit<TState>(name.English, state => offer.Apply(state, item)))))))),
            };

        private static PromptRoute<T> Labeled(Command<TState> command, Func<GetBaseClass, LocalizeStringPair, IO<(int Option, IO<T> Then)>> add)
            => new(GetResult.Option, (getter, _) => Shown(getter, command.Name.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState))).Bind(static name => ScriptWord.OptionName(name))).Bind(name => add(getter, name)));
    }

    // --- [LOWERING]

    internal static Seq<PromptRoute<T>> Choose<T>(Seq<(string Name, Func<RhinoDoc, IO<T>> Chosen)> choices)
        => Words(choices.Map(static choice => choice.Name), static name => ScriptWord.OptionName(name)).Zip(choices, static (word, choice) => Worked(word, (getter, doc, name) =>
            Plain(getter, name, None, hidden: false, () => choice.Chosen(doc)))).Strict();

    internal static Seq<PromptRoute<T>> Of<TState, T>(Seq<Property<TState>> properties, TState state, Func<Commit<TState>, IO<T>> changed,
        Seq<Row<TState>> rows, Option<Func<IO<T>>> afterOperation, Seq<TState> targets = default) where TState : notnull {
        Listing<TState, T> listing = new(state, changed, afterOperation, targets);
        return (properties.Choose(listing.Property) + rows.Bind(listing.Rows)).Strict();
    }

    [Description("An option for each item, or one that lists them where an item has no word of its own or two have the same")]
    internal static Seq<PromptRoute<T>> Choices<TValue, T>(string prompt, Seq<TValue> items, Option<TValue> current, Func<TValue, IO<T>> chosen) where TValue : notnull
        => items.Traverse(static item => ScriptWord.OptionName(NameOf(item), Item.Named(unit, item).Name).Map(name => (Item: item, Name: name))).As()
            .Bind(static options => Conversions.Unique(options, static entry => entry.Name.English, StringComparer.OrdinalIgnoreCase)).Match(
            Succ: options => options.Map(entry => new PromptRoute<T>(GetResult.Option, (getter, _) =>
                Shown(getter, entry.Name).Bind(name => Plain(getter, name, None, hidden: false, () => chosen(entry.Item))))).Strict(),
            Fail: _ => [Worked<T>(prompt, (getter, _, name) => ListedValues(getter, name, items, current, chosen))]);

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

    private static Option<PromptRoute<T>> Lowered<TState, TValue, T>(
        Property<TState, TValue> property, TState state, Func<Commit<TState>, IO<T>> changed, Seq<TState> targets, Func<TValue, string>? named = null)
        where TState : notnull where TValue : notnull {
        Option<TValue> current = property.Read(state);
        Domain<TValue> domain = property.Domain(state);
        return (property, current, domain, StateShape.Of<TValue>()) switch {
            (Property<TState, Point3d> point, Option<Point3d> start, _, _) => Some(Row((getter, doc, name) =>
                Plain(getter, name, None, hidden: false, () => Prompt.Of(point.Name, new PointRequest { Default = start }).Ask(doc)
                    .Bind(pick => Committed(point, state, pick.Point, doc, changed))))),
            (Property<TState, System.Drawing.Color> color, Option<System.Drawing.Color> start, _, _) => Some(Row((getter, doc, name) =>
                use(() => new OptionColor(Conversions.Unset(start), allowAlpha: true)).Bind(holder => Held(name, () => getter.AddOptionColor(name, ref holder),
                    IO.lift(() => holder.CurrentValue).Bind(value => Committed(color, state, value, doc, changed)))))),
            (Property<TState, Unicolour> color, _, not Domain<Unicolour>.Offered, _) =>
                Lowered(color.Mapped(static held => RhinoTheme.ToColor(held), static (System.Drawing.Color picked) => RhinoTheme.ToUnicolour(picked)), state, changed, targets),
            (Property<TState, string> text, Option<string> start, Domain<string>.Text, _) => Some(Row((getter, doc, name) =>
                use(() => new OptionString(Conversions.Unset(start))).Bind(holder => Held(name, () => getter.AddOptionString(name, ref holder),
                    IO.lift(() => holder.CurrentValue).Bind(value => Committed(text, state, value, doc, changed)))))),
            (_, _, not Domain<TValue>.Offered, StateShape.Sequence or StateShape.Mapping or StateShape.Maybe or StateShape.Record) => None,
            (_, _, Domain<TValue>.Measured { Scale: var scale }, _) => Some(Row((getter, doc, name) =>
                from space in IO.lift(() => TypedInput.SpaceOf(getter, doc))
                from units in DocumentUnits.Read(doc, space)
                let offered = targets.Count > 1 ? scale.Within(double.NegativeInfinity, double.PositiveInfinity) : scale
                from option in Numbered(getter, name, offered, current, units.Length, number => IO.lift(() => domain.Decoded(current, number))
                    .Bind(value => Committed(property, state, value, doc, changed, space, targets)))
                select option)),
            (_, _, Domain<TValue>.Text or Domain<TValue>.File, _) => Some(Row((getter, doc, name) =>
                Plain(getter, name, property.In(new Snapshot<TState>(Seq(state), static (_, _) => unitIO) { Format = RhinoQuantities.Of(doc) }).Text,
                    hidden: false,
                    () => Prompt.Of(property.Name, new ValueRequest<TValue>(domain) { Default = current }).Ask(doc)
                        .Bind(entered => Committed(property, state, entered, doc, changed))))),
            _ => Offered(domain) switch {
                [] => None,
                [var only] when current.Exists(held => held.Equals(only)) => None,
                [var only] => Some(Row((getter, doc, name) =>
                    IO.lift(Valued(Named([only], named))).Bind(words => Plain(getter, name, Some(words[0].Local), hidden: false, () => Committed(property, state, only, doc, changed))))),
                [var cleared, var set] => Some(Row((getter, doc, name) =>
                    Toggled(getter, name, (Cleared: cleared, Set: set), current.Exists(held => held.Equals(set)), value => Committed(property, state, value, doc, changed), named))),
                var items => Some(Row((getter, doc, name) => ListedValues(getter, name, items, current, item => Committed(property, state, item, doc, changed), named))),
            },
        };

        PromptRoute<T> Row(Func<GetBaseClass, RhinoDoc, LocalizeStringPair, IO<(int Option, IO<T> Then)>> add)
            => new(GetResult.Option, (getter, doc) =>
                from name in Shown(getter, ScriptWord.OptionName(property))
                from option in add(getter, doc, name)
                from varied in IO.lift(() => getter.SetOptionVaries(option.Option, current.IsNone))
                select option);
    }

    private static PromptRoute<T> Worked<T>(string word, Func<GetBaseClass, RhinoDoc, LocalizeStringPair, IO<(int Option, IO<T> Then)>> add)
        => new(GetResult.Option, (getter, doc) => Shown(getter, ScriptWord.OptionName(word)).Bind(name => add(getter, doc, name)));

    private static IO<T> Committed<TState, TValue, T>(
        Property<TState, TValue> property, TState state, TValue value, RhinoDoc doc, Func<Commit<TState>, IO<T>> changed, Option<Space> space = default,
        Seq<TState> targets = default)
        where TState : notnull where TValue : notnull {
        Seq<TState> offered = targets.Filter(target => property.Read(target).IsSome).Strict();
        Fin<TState> Write(TState target) => offered.Count > 1
            ? property.Read(target).IsSome ? property.Written(target, value, offered, EditPhase.Commit) : target
            : property.Written(target, value);
        return from format in IO.lift(() => RhinoQuantities.Of(doc, space))
               from next in IO.lift(() => Write(state).MapFail(error => {
                   Error reason = property.Domain(state).Admitted(value, format, static sentence => LocalText.Of(sentence).Local).Match(Succ: _ => error, Fail: static refusal => refusal);
                   return Error.New(LocalText.Of("{0} cannot be “{1}”. {2}", ScriptWord.Option(property), property.Domain(state).Written(format, value), reason.Message).Local, reason);
               }))
               let stop = offered.Count(target => property.Domain(target).Nearest(value).Refusal.IsSome)
               let said = stop is 0 ? property.Said(next, format)
                   : string.Create(format.Culture, $"{property.Name} {property.Domain(state).Written(format, value)} · {stop} of {offered.Count} stopped at their limits")
               from committed in changed(new Commit<TState>(said, target => EqualityComparer<TState>.Default.Equals(target, state) ? next : Write(target)))
               select committed;
    }

    // --- [HOLDERS]

    private static IO<(int Option, IO<T> Then)> Held<T>(LocalizeStringPair name, Func<int> add, IO<T> then)
        => IO.lift(add).Bind(index => IO.lift(Fault.Unless(index > 0, RhinoReason.Declined, name.English).Map(_ => (Option: index, Then: then))));

    private static IO<(int Option, IO<T> Then)> Plain<T>(GetBaseClass getter, LocalizeStringPair name, Option<string> shown, bool hidden, Func<IO<T>> chosen)
        => Held(name, () => getter.AddOption(name, shown.Filter(CommandLineOption.IsValidOptionValueName)
            .Map(static text => new LocalizeStringPair(text, text)).ValueUnsafe(), hidden), IO.lift(chosen).Flatten());

    private static IO<(int Option, IO<T> Then)> Toggled<TValue, T>(
        GetBaseClass getter, LocalizeStringPair name, (TValue Cleared, TValue Set) values, bool current, Func<TValue, IO<T>> chosen, Func<TValue, string>? named)
        where TValue : notnull
        => IO.lift(Valued(Named([values.Cleared, values.Set], named)))
            .Bind(words => use(() => new OptionToggle(current, words[0], words[1])))
            .Bind(holder => Held(name, () => getter.AddOptionToggle(name, ref holder),
                IO.lift(() => holder.CurrentValue).Bind(flag => chosen(flag ? values.Set : values.Cleared))));

    private static IO<(int Option, IO<T> Then)> ListedValues<TValue, T>(GetBaseClass getter, LocalizeStringPair name, Seq<TValue> items, Option<TValue> current,
        Func<TValue, IO<T>> chosen, Func<TValue, string>? named = null) where TValue : notnull
        => from words in IO.lift(Valued(Named(items, named)))
           let at = current.Bind(held => items.Map(static (item, index) => (Item: item, Index: index)).Find(row => row.Item.Equals(held)).Map(static row => row.Index))
           from option in Listed(getter, name, words, at, index => IO.lift(Conversions.Required(items.At(index))).Bind(chosen))
           select option;

    private static IO<(int Option, IO<T> Then)> Listed<T>(GetBaseClass getter, LocalizeStringPair name, Seq<LocalizeStringPair> words, Option<int> current, Func<int, IO<T>> chosen)
        => Held(name, () => getter.AddOptionList(name, words, current.IfNone(0)),
            IO.lift(() => Conversions.Required(getter.Option())).Bind(option => chosen(option.CurrentListOptionIndex)));

    private static IO<(int Option, IO<T> Then)> Numbered<TValue, T>(
        GetBaseClass getter, LocalizeStringPair name, Scale scale, Option<TValue> current, LengthUnit length, Func<double, IO<T>> chosen) where TValue : notnull {
        double seed = scale.Notation.Shown(current.Bind(Domain.Number).IfNone(0d), length);
        Option<double> low = Bounded(scale, scale.Low, length);
        Option<double> high = Bounded(scale, scale.High, length);
        IO<T> Based(Func<double> shown) => IO.lift(() => scale.Notation.Based(shown(), length)).Bind(chosen);
        return (Native.Available, scale.Notation.Format, FitsInteger<TValue>(scale)) switch {
            (true, not rhino_number_format.general, false) => Measured(getter, name, scale.Notation.Format, seed, low, high, Based),
            (_, _, true) => use(() => new OptionInteger(
                    int.CreateSaturating(double.Round(seed, MidpointRounding.ToEven)),
                    low.Map(static lower => int.CreateSaturating(double.Ceiling(lower))).IfNone(int.MinValue),
                    high.Map(static upper => int.CreateSaturating(double.Floor(upper))).IfNone(int.MaxValue)))
                .Bind(holder => Held(name, () => getter.AddOptionInteger(name, ref holder), Based(() => holder.CurrentValue))),
            _ => use(() => low.IsNone && high.IsNone ? new OptionDouble(seed) : new OptionDouble(seed, Conversions.Unset(low), Conversions.Unset(high)))
                .Bind(holder => Held(name, () => getter.AddOptionDouble(
                    name, ref holder, scale.Notation.Symbol(length).Map(symbol => string.Create(LocalText.Culture, $"{name.Local} ({symbol})")).ValueUnsafe()), Based(() => holder.CurrentValue))),
        };
    }

    private static unsafe IO<(int Option, IO<T> Then)> Measured<T>(
        GetBaseClass getter, LocalizeStringPair name, rhino_number_format format, double seed, Option<double> low, Option<double> high, Func<Func<double>, IO<T>> based)
        => from value in IO.lift(() => GC.AllocateArray<double>(1, pinned: true))
           from seeded in IO.lift(() => value[0] = seed)
           from index in IO.lift(Native.Value<int>(name.English, added => Native.Sent(name.English, english => Native.Sent(name.Local, localized => {
               rhino_number_option option = new() {
                   english = english,
                   localized = localized,
                   value = (double*)Marshal.UnsafeAddrOfPinnedArrayElement(value, 0),
                   range = new Interval(Conversions.Unset(low), Conversions.Unset(high)),
                   format = format,
               };
               return PlugInNative.rhino_number_option_add((CRhinoGet*)getter.NonConstPointer(), &option, added);
           })), getter, value))
           select (Option: index, Then: based(() => value[0]));

    internal static bool Integral<TValue>() => !typeof(TValue).IsEnum && Type.GetTypeCode(typeof(TValue)) is >= TypeCode.SByte and <= TypeCode.UInt64;

    internal static bool FitsInteger<TValue>(Scale scale)
        => scale.Notation is Notation.Number
           && !typeof(TValue).IsEnum && Type.GetTypeCode(typeof(TValue)) is TypeCode.SByte or TypeCode.Byte or TypeCode.Int16 or TypeCode.UInt16 or TypeCode.Int32;

    internal static Option<double> Bounded(Scale scale, Limit end, LengthUnit length)
        => Conversions.Present(end.At)
            .Filter(_ => end.Refusal.IsNone && !scale.Signed && scale.Curve is not ScaleCurve.Periodic)
            .Bind(value => Conversions.Present(scale.Notation.Shown(value, length)));

    // --- [WORDS]

    [Description("The word of an option on the prompt. Where an earlier option has the same translation the English word stands, so typing reaches both")]
    private static IO<LocalizeStringPair> Shown(GetBaseClass getter, Fin<LocalizeStringPair> word)
        => IO.lift(() => word.Map(name => s_shown.GetValue(getter, static _ => new(StringComparer.CurrentCultureIgnoreCase)).TryAdd(name.Local, name)
            ? name : new LocalizeStringPair(name.English, name.English)));

    internal static IO<Unit> Cleared(GetBaseClass getter)
        => IO.lift(() => {
            getter.ClearCommandOptions();
            return ignore(s_shown.Remove(getter));
        });

    [Description("Names that each leave a word of their own at the command line. One that leaves none, or the word of another, goes by its place as well, as Section 1.1 beside Section 11")]
    private static Seq<string> Words(Seq<string> names, Func<string, Fin<LocalizeStringPair>> worded) {
        Seq<Option<string>> words = names.Map(name => worded(name).ToOption().Map(static word => word.English)).Strict();
        return names.Map((name, index) => words[index].Exists(word => words.Count(other => other.Exists(held => string.Equals(held, word, StringComparison.OrdinalIgnoreCase))) is 1)
            ? name : string.Create(CultureInfo.InvariantCulture, $"Item{index + 1}{name}")).Strict();
    }

    private static Fin<Seq<LocalizeStringPair>> Valued(Seq<(string Name, Seq<string> Said)> choices)
        => Words(choices.Map(static choice => choice.Name), static name => ScriptWord.OptionValue(name)).Zip(choices, static (name, choice) => ScriptWord.OptionValue(name, choice.Said))
            .Traverse(identity).As();

    [Description("The script word of each choice where it has one of its own, and the label it goes by where not, with what a panel translates")]
    private static Seq<(string Name, Seq<string> Said)> Named<TValue>(Seq<TValue> items, Func<TValue, string>? named) where TValue : notnull {
        Seq<Option<string>> words = items.Map(static item => ScriptValue.Of(item).Word).Strict();
        return items.Map((item, index) => {
            string label = named?.Invoke(item) ?? Item.Named(unit, item).Name;
            return (words[index].Filter(word => words.Count(other => other == Some(word)) is 1).IfNone(label),
                item is bool ? words[index].Fold(Seq(label), static (said, word) => said.Add($"Value.{word}")) : Seq(label));
        }).Strict();
    }

    [Description("The word a prompt offers for one of the choices")]
    internal static Option<string> WordOf<TValue>(Seq<TValue> items, TValue value, Option<Func<TValue, string>> named) where TValue : notnull
        => from place in items.Map(static (item, index) => (Item: item, Index: index)).Find(row => row.Item.Equals(value)).Map(static row => row.Index)
           from words in Valued(Named(items, named.Match<Func<TValue, string>?>(Some: identity, None: static () => null))).ToOption()
           select words[place].English;

    internal static Fin<LocalizeStringPair> Worded<TValue>(TValue value) where TValue : notnull => ScriptWord.OptionValue(NameOf(value), Item.Named(unit, value).Name);

    private static string NameOf<TValue>(TValue value) where TValue : notnull
        => ScriptValue.Of(value).Word.IfNone(() => Item.Named(unit, value).Name);
}

internal static class TypedInput {
    internal static PromptRoute<T> Of<T, TValue>(Domain<TValue> domain, Func<TValue, IO<T>> then, Option<TValue> @default) where TValue : notnull
        => (domain, then, @default) switch {
            (Domain<TValue>.Measured { Scale: var scale }, _, _) => new(GetResult.Number, (getter, doc) => IO.lift(() => {
                getter.AcceptNumber(enable: true, acceptZero: scale.Nearest(0d).Refusal.IsNone);
                @default.Bind(Domain.Number).Iter(based => getter.SetDefaultNumber(scale.Notation.Shown(based, Viewports.Units(doc, Optional(doc.Views.ActiveView).Map(static view => view.ActiveViewport)))));
                return (Option: 0, Then: IO.lift(() => {
                    Space space = SpaceOf(getter, doc);
                    return space.Read(doc).Bind(held => domain.Entered(@default, scale.Notation.Based(getter.Number(), held.Unit), RhinoQuantities.Of(doc, space)));
                }).Bind(then));
            })),
            (Domain<string> rule, Func<string, IO<T>> text, Option<string> seed) => Taken(
                rule, GetResult.String, seed, static getter => getter.AcceptString(enable: true), static (getter, value) => getter.SetDefaultString(value),
                (getter, _) => IO.lift(() => rule.Entered(getter.StringResult())), text),
            (Domain<System.Drawing.Color> rule, Func<System.Drawing.Color, IO<T>> color, Option<System.Drawing.Color> seed) => Taken(
                rule, GetResult.Color, seed, static getter => getter.AcceptColor(enable: true), static (getter, value) => getter.SetDefaultColor(value),
                static (getter, _) => IO.lift(getter.Color), color),
            (Domain<PointPick> rule, Func<PointPick, IO<T>> pick, Option<PointPick> seed) => Taken(
                rule, GetResult.Point, seed, static getter => getter.AcceptPoint(enable: true), static (getter, value) => getter.SetDefaultPoint(value.Point),
                static (getter, doc) => PointPick.Typing(getter, doc), pick),
            (Domain<Point3d> rule, Func<Point3d, IO<T>> point, Option<Point3d> seed) => Taken(
                rule, GetResult.Point, seed, static getter => getter.AcceptPoint(enable: true), static (getter, value) => getter.SetDefaultPoint(value),
                static (getter, _) => IO.lift(getter.Point), point),
            (Domain<TValue>.Any or Domain<TValue>.Offered or Domain<TValue>.Text or Domain<TValue>.File, _, _)
                => new(GetResult.NoResult, static (_, _) => IO.fail<(int, IO<T>)>(Fault.Of(RhinoReason.Mismatched, typeof(TValue)))),
        };

    private static PromptRoute<T> Taken<T, TValue>(
        Domain<TValue> domain, GetResult result, Option<TValue> seed, Action<GetBaseClass> enable, Action<GetBaseClass, TValue> set,
        Func<GetBaseClass, RhinoDoc, IO<TValue>> read, Func<TValue, IO<T>> then) where TValue : notnull
        => PromptRoute<T>.Of(result, getter => {
            enable(getter);
            seed.Iter(value => set(getter, value));
        }, (getter, doc) => read(getter, doc).Bind(value => IO.lift(() => domain.Admitted(value))).Bind(then));

    internal static Space SpaceOf(GetBaseClass getter, RhinoDoc doc)
        => Viewports.SpaceIn((Optional(getter.View()) || Optional(doc.Views.ActiveView)).Map(static view => view.ActiveViewport));

    extension(Domain<string> domain) {
        internal Fin<string> Entered(string value, [CallerMemberName] string subject = "")
            => domain is Domain<string>.File { Rules: var rules } ? Filed(rules, value, subject) : domain.Admitted(value);
    }

    private static Fin<string> Filed(FileRules rules, string value, string subject) {
        string path = rules.Kinds.Bind(static kind => kind.Extensions).Head
            .Filter(_ => rules.Choice == FileChoice.Save && Path.GetFileName(value).Length > 0 && !Path.HasExtension(value))
            .Map(extension => $"{value}.{extension.TrimStart('.')}").IfNone(value);
        return ScriptValue.Fits(rules, subject, path).Map(_ => path);
    }

    extension<T>(Domain<T> domain) where T : notnull {
        internal Fin<T> Decoded(Option<T> current, double based)
            => (domain is Domain<T>.Measured { Scale.Notation: Notation.Number } && PromptOptions.Integral<T>() && !double.IsInteger(based)
                ? None
                : Domain.Numbered(current, based)).IfNone(() => Fault.Of(RhinoReason.Mismatched, (typeof(T), based)));

        internal Fin<T> Entered(Option<T> current, double based, QuantityFormat format) => domain.Decoded(current, based).Bind(value => domain.Admitted(value, format));
    }

    extension(Notation notation) {
        internal rhino_number_format Format
            => notation switch {
                Notation.Spatial { Power: 1 } => rhino_number_format.distance,
                Notation.Angle { Unit: UnitsNet.Units.AngleUnit.Radian } => rhino_number_format.radians,
                Notation.Angle { Unit: UnitsNet.Units.AngleUnit.Degree } => rhino_number_format.degrees,
                Notation.Spatial or Notation.Angle or Notation.Physical or Notation.Number or Notation.Time => rhino_number_format.general,
            };
    }
}
