using System.Buffers;
using System.Globalization;

namespace Rasm.Drafting.Naming;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record NameRefusal(Option<NameField> Field, string Found, DraftingReason Reason) {
    internal Fault<DraftingReason> In(string text) => Fault.Of(Reason, Field.Map(field => $"{field.Key} '{Found}' in {text}").IfNone(() => $"'{Found}' in {text}"));
}

public sealed record NameField(string Key, string Characters, int MinWidth = 1, Option<int> MaxWidth = default, bool Required = true) {
    public Option<int> FirstNumber { get; init; }
    public Seq<(string Code, string Meaning)> Codes { get; init; }
    public Option<Clause> Source { get; init; }

    public bool Fits(int length) => length >= MinWidth && length <= MaxWidth.IfNone(int.MaxValue);

    public Option<int> Rank(ReadOnlySpan<char> value) => Classify(value).Rank;

    internal (Option<int> Rank, Option<DraftingReason> Refusal) Classify(ReadOnlySpan<char> value, SearchValues<char>? allowed = null) {
        return !Fits(value.Length) ? (None, DraftingReason.Width)
            : (allowed is null ? value.ContainsAnyExcept(Characters) : value.ContainsAnyExcept(allowed)) ? (None, DraftingReason.Characters)
            : FirstNumber.IsNone ? Listed(value, Codes.AsSpan())
            : int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out int number) && number >= FirstNumber.IfNone(0) ? (number, None) : (None, DraftingReason.Range);

        static (Option<int>, Option<DraftingReason>) Listed(ReadOnlySpan<char> text, ReadOnlySpan<(string Code, string Meaning)> codes) {
            for (int index = 0; index < codes.Length; index++)
                if (text.StartsWith(codes[index].Code, StringComparison.Ordinal))
                    return (index, None);
            return codes.IsEmpty ? (0, None) : (None, DraftingReason.Unlisted);
        }
    }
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
                ? fields.Map((_, index) => (Slot: slots[index], standard.Classify(index, text.AsSpan(slots[index])).Rank))
                    .Traverse(static part => part.Rank.IsSome ? Some(part) : None).As()
                : count > fields.Count ? None
                : fields.Index().Reverse().Aggregate(HashMap((count, Seq<(System.Range Slot, Option<int> Rank)>())), (suffixes, field) => {
                    HashMap<int, Seq<(System.Range Slot, Option<int> Rank)>> skipped = field.Item.Required
                        ? []
                        : suffixes.Map(static parts => (default(System.Range), Option<int>.None).Cons(parts));
                    return suffixes.AsIterable().Fold(skipped, (matches, suffix) => {
                        int token = suffix.Key - 1;
                        return token >= 0 && token <= field.Index && standard.Classify(field.Index, text.AsSpan(slots[token])).Rank is { IsSome: true } rank
                            ? matches.AddOrUpdate(token, (slots[token], rank).Cons(suffix.Value))
                            : matches;
                    });
                }).Find(0);
        }

        internal override Seq<NameRefusal> Refusals(NamingStandard standard, string text) {
            string[] tokens = text.Split(Separator);
            Seq<NameRefusal> unused = toSeq(tokens).Map(static token => new NameRefusal(None, token, DraftingReason.Surplus)).Strict();
            Seq<NameRefusal>[] surplus = [.. Enumerable.Range(0, tokens.Length + 1).Select(unused.Skip)];
            return standard.Fields.Rev().Fold(surplus, (rest, field) => [
                .. rest.Select((after, at) => {
                    Seq<NameRefusal> skipped = field.Required ? new NameRefusal(field, "", DraftingReason.Missing).Cons(after) : after;
                    Seq<NameRefusal> taken = at == tokens.Length
                        ? skipped
                        : field.Classify(tokens[at]).Refusal.Map(reason => new NameRefusal(field, tokens[at], reason)).ToSeq() + rest[at + 1];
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

        internal override Option<Seq<(System.Range Slot, Option<int> Rank)>> Parse(NamingStandard standard, string text)
            => Slots(standard, text).Traverse(static part => part.Refusal.IsNone ? Some((part.Slot, part.Rank)) : None).As();

        internal override Seq<NameRefusal> Refusals(NamingStandard standard, string text)
            => Slots(standard, text).Choose((index, part) => part.Refusal.Map(reason =>
                new NameRefusal(reason == DraftingReason.Surplus ? None : standard.Fields[index], text[part.Slot], reason)));

        private Seq<(System.Range Slot, Option<int> Rank, Option<DraftingReason> Refusal)> Slots(NamingStandard standard, string text)
            => standard.Starts.Map((at, index) => {
                NameField field = standard.Fields[index];
                int start = int.Min(at, text.Length);
                int remaining = text.Length - start;
                int width = field.MaxWidth.IfNone(remaining);
                return remaining switch {
                    0 => (default, None, field.Required ? DraftingReason.Missing : None),
                    _ when index == standard.Fields.Count - 1 => SuffixSeparator.Exists(separator => text[start] != separator || remaining is 1)
                        ? (start..text.Length, None, DraftingReason.Surplus) : Ranked((start + SuffixSeparator.Count())..text.Length),
                    _ when width > remaining => (start..text.Length, None, DraftingReason.Width),
                    _ => text.AsSpan(start, width).TrimEnd(Pad).Length switch {
                        0 when field.Required => (start..start, None, DraftingReason.Missing),
                        0 when width == remaining => (start..text.Length, None, DraftingReason.Surplus),
                        0 => (start..start, None, None),
                        var length => Ranked(start..(start + length)),
                    },
                };

                (System.Range, Option<int>, Option<DraftingReason>) Ranked(System.Range slot) {
                    (Option<int> rank, Option<DraftingReason> refusal) = standard.Classify(index, text.AsSpan(slot));
                    return (slot, rank, refusal);
                }
            });
    }

    internal abstract bool CanReplace(ReadOnlySpan<char> value, bool unambiguousPrefix);
    internal abstract string Compose(Seq<NameField> fields, HashMap<string, string> entries);
    internal abstract Option<Seq<(System.Range Slot, Option<int> Rank)>> Parse(NamingStandard standard, string text);
    internal abstract Seq<NameRefusal> Refusals(NamingStandard standard, string text);
}
