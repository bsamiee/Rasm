using System.Buffers;
using System.ComponentModel;
using System.Globalization;

namespace Rasm.Drafting.Naming;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record NameRefusal(Option<NameField> Field, string Found, DraftingReason Reason) {
    internal Fault<DraftingReason> In(string text) => Fault.Of(Reason, Field.Map(field => $"{field.Key} '{Found}' in {text}").IfNone($"'{Found}' in {text}"));
}

public sealed record NameField(string Key, string Characters, int MinWidth = 1, Option<int> MaxWidth = default, bool Required = true) {
    [Description("Least number the field takes, which makes it the sequence a series counts by")]
    public Option<int> FirstNumber { get; init; }

    [Description("Codes a value opens with and what they mean, in the order names sort. Any value goes where there are none")]
    public Seq<(string Code, string Meaning)> Codes { get; init; }

    public Option<Clause> Source { get; init; }

    public bool Fits(int length) => length >= MinWidth && MaxWidth.ForAll(max => length <= max);

    public Option<int> Rank(ReadOnlySpan<char> value) => Rank(value, allowed: null);

    internal Option<int> Rank(ReadOnlySpan<char> value, SearchValues<char>? allowed)
        => (Fits(value.Length) && !(allowed is null ? value.ContainsAnyExcept(Characters) : value.ContainsAnyExcept(allowed)), FirstNumber.IsSome, Codes.IsEmpty) switch {
            (false, _, _) => None,
            (true, true, _) => int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out int number) && number >= FirstNumber.IfNone(0) ? Some(number) : None,
            (true, false, true) => Some(0),
            (true, false, false) => Listed(value, 0),
        };

    private Option<int> Listed(ReadOnlySpan<char> value, int at)
        => at == Codes.Count ? None : value.StartsWith(Codes[at].Code, StringComparison.Ordinal) ? Some(at) : Listed(value, at + 1);

    internal Option<DraftingReason> Refusal(ReadOnlySpan<char> value)
        => (Fits(value.Length), value.ContainsAnyExcept(Characters), FirstNumber.IsSome, Rank(value).IsSome) switch {
            (false, _, _, _) => DraftingReason.Width,
            (true, true, _, _) => DraftingReason.Characters,
            (true, false, true, false) => DraftingReason.Range,
            (true, false, false, false) => DraftingReason.Unlisted,
            (true, false, _, true) => None,
        };
}

public closed record NameLayout {
    public sealed record Delimited(char Separator) : NameLayout {
        internal override bool CanReplace(ReadOnlySpan<char> value, bool unambiguousPrefix) => unambiguousPrefix && !value.Contains(Separator);

        internal override string Compose(Seq<NameField> fields, HashMap<string, string> entries) => string.Join(Separator, fields.Map(field => entries.Find(field.Key)).Somes());

        internal override Option<Seq<(System.Range Slot, Option<int> Rank)>> Parse(NamingStandard standard, string text) {
            Seq<NameField> fields = standard.Fields;
            System.Range[] slots = new System.Range[fields.Count + 1];
            int count = text.AsSpan().Split(slots, Separator);
            return count == fields.Count
                ? fields.Map((_, index) => standard.Rank(index, text.AsSpan(slots[index])).Map(rank => (slots[index], Some(rank)))).Traverse(static part => part).As()
                : count > fields.Count ? None
                : fields.Index().Reverse().Aggregate(HashMap((count, Seq<(System.Range Slot, Option<int> Rank)>())), (suffixes, field) => {
                    HashMap<int, Seq<(System.Range Slot, Option<int> Rank)>> skipped = field.Item.Required
                        ? []
                        : suffixes.Map(static parts => (default(System.Range), Option<int>.None).Cons(parts));
                    return suffixes.AsIterable().Fold(skipped, (matches, suffix) => {
                        int token = suffix.Key - 1;
                        return token >= 0 && token <= field.Index && standard.Rank(field.Index, text.AsSpan(slots[token])) is { IsSome: true } rank
                            ? matches.AddOrUpdate(token, (slots[token], rank).Cons(suffix.Value))
                            : matches;
                    });
                }).Find(0);
        }

        internal override Seq<NameRefusal> Refusals(Seq<NameField> fields, string text) {
            string[] tokens = text.Split(Separator);
            Seq<NameRefusal>[] surplus = [
                .. Enumerable.Range(0, tokens.Length + 1).Select(at => toSeq(tokens[at..]).Map(static token => new NameRefusal(None, token, DraftingReason.Surplus)).Strict()),
            ];
            return fields.Rev().Fold(surplus, (rest, field) => [
                .. rest.Select((after, at) => {
                    Seq<NameRefusal> skipped = field.Required ? new NameRefusal(field, "", DraftingReason.Missing).Cons(after) : after;
                    Seq<NameRefusal> taken = at == tokens.Length
                        ? skipped
                        : field.Refusal(tokens[at]).Map(reason => new NameRefusal(field, tokens[at], reason)).ToSeq() + rest[at + 1];
                    return taken.Count <= skipped.Count ? taken : skipped;
                }),
            ])[0];
        }
    }

    public sealed record Positional(char Pad, Option<char> SuffixSeparator = default) : NameLayout {
        internal override bool CanReplace(ReadOnlySpan<char> value, bool unambiguousPrefix) => value is [.., var last] && last != Pad;

        internal override string Compose(Seq<NameField> fields, HashMap<string, string> entries) {
            Seq<Option<string>> values = fields.Map(field => entries.Find(field.Key)).Strict();
            int last = values.AsSpan().LastIndexOfAnyExcept(Option<string>.None);
            return string.Concat(values.Take(last + 1).Choose((index, entry) => index == fields.Count - 1
                ? entry.Map(text => SuffixSeparator.Map(separator => $"{separator}{text}").IfNone(text))
                : fields[index].MaxWidth.Map(width => entry.Map(text => text.PadRight(width, Pad)).IfNone(() => new string(Pad, width))) | entry));
        }

        internal override Option<Seq<(System.Range Slot, Option<int> Rank)>> Parse(NamingStandard standard, string text) {
            Seq<NameField> fields = standard.Fields;
            return Starts(fields, text.Length).Map((start, index) => Slice(index, start)).Traverse(static part => part).As();

            Option<(System.Range Slot, Option<int> Rank)> Slice(int index, int start) {
                NameField field = fields[index];
                int remaining = text.Length - start;
                int width = field.MaxWidth.IfNone(remaining);
                return remaining switch {
                    0 => field.Required ? None : Some((default(System.Range), Option<int>.None)),
                    _ when index == fields.Count - 1 => SuffixSeparator.Exists(separator => text[start] != separator)
                        ? None : Ranked((start + SuffixSeparator.Count())..text.Length),
                    _ when width > remaining => None,
                    _ => text.AsSpan(start, width).TrimEnd(Pad).Length switch {
                        0 => field.Required || width == remaining ? None : Some((start..start, Option<int>.None)),
                        var length => Ranked(start..(start + length)),
                    },
                };

                Option<(System.Range Slot, Option<int> Rank)> Ranked(System.Range slot)
                    => standard.Rank(index, text.AsSpan(slot)).Map(rank => (slot, Some(rank)));
            }
        }

        internal override Seq<NameRefusal> Refusals(Seq<NameField> fields, string text) {
            return Starts(fields, text.Length).Choose((index, start) => Refusal(fields[index], index == fields.Count - 1, text[start..]));

            Option<NameRefusal> Refusal(NameField field, bool last, string rest)
                => (rest, last) switch {
                    ("", _) => Refused(field, ""),
                    (_, true) when SuffixSeparator.Exists(separator => rest[0] != separator || rest.Length is 1) => new NameRefusal(None, rest, DraftingReason.Surplus),
                    (_, true) => Refused(field, rest[SuffixSeparator.Count()..]),
                    (_, false) when field.MaxWidth.Exists(width => width > rest.Length) => new NameRefusal(field, rest, DraftingReason.Width),
                    (_, false) => rest[..field.MaxWidth.IfNone(rest.Length)] switch {
                        var slot when !field.Required && slot.Length == rest.Length && slot.All(symbol => symbol == Pad) => new NameRefusal(None, slot, DraftingReason.Surplus),
                        var slot => Refused(field, slot.TrimEnd(Pad)),
                    },
                };

            static Option<NameRefusal> Refused(NameField field, string found)
                => (found is "" ? Some(DraftingReason.Missing).Filter(_ => field.Required) : field.Refusal(found)).Map(reason => new NameRefusal(field, found, reason));
        }

        private static Seq<int> Starts(Seq<NameField> fields, int length)
            => fields.Scan(0L, static (start, field) => start + field.MaxWidth.IfNone(0)).Take(fields.Count).Map(start => (int)long.Min(start, length)).Strict();
    }

    internal abstract Seq<NameRefusal> Refusals(Seq<NameField> fields, string text);
    internal abstract bool CanReplace(ReadOnlySpan<char> value, bool unambiguousPrefix);
    internal abstract string Compose(Seq<NameField> fields, HashMap<string, string> entries);
    internal abstract Option<Seq<(System.Range Slot, Option<int> Rank)>> Parse(NamingStandard standard, string text);
}
