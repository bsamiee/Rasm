namespace Rasm.Drafting.Designations;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record NameLayout {
    public sealed record Delimited(char Separator) : NameLayout {
        internal override (int Kind, char Symbol, Option<char> Suffix) Order => (0, Separator, None);
        internal override bool CanReplace(ReadOnlySpan<char> value, bool unambiguousPrefix) => unambiguousPrefix && !value.Contains(Separator);

        internal override string Compose(Seq<NameField> fields, HashMap<NameField, string> entries) => string.Join(Separator, fields.Map(entries.Find).Somes());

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
    }

    public sealed record Positional(char Pad, Option<char> SuffixSeparator = default) : NameLayout {
        internal override (int Kind, char Symbol, Option<char> Suffix) Order => (1, Pad, SuffixSeparator);
        internal override bool CanReplace(ReadOnlySpan<char> value, bool unambiguousPrefix) => value is [.., var last] && last != Pad;

        internal override string Compose(Seq<NameField> fields, HashMap<NameField, string> entries) {
            Seq<Option<string>> values = fields.Map(entries.Find).Strict();
            int last = values.AsSpan().LastIndexOfAnyExcept(Option<string>.None);
            return string.Concat(values.Take(last + 1).Choose((index, entry) => index == fields.Count - 1
                ? entry.Map(text => SuffixSeparator.Map(separator => $"{separator}{text}").IfNone(text))
                : fields[index].MaxWidth.Map(width => entry.Map(text => text.PadRight(width, Pad)).IfNone(() => new string(Pad, width))) | entry));
        }

        internal override Option<Seq<(System.Range Slot, Option<int> Rank)>> Parse(NamingStandard standard, string text) {
            Seq<NameField> fields = standard.Fields;
            return fields.Scan(0L, static (start, field) => start + field.MaxWidth.IfNone(0)).Take(fields.Count)
                .Map((start, index) => Slice(index, (int)long.Min(start, text.Length))).Traverse(static part => part).As();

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
    }

    internal abstract (int Kind, char Symbol, Option<char> Suffix) Order { get; }
    internal abstract bool CanReplace(ReadOnlySpan<char> value, bool unambiguousPrefix);
    internal abstract string Compose(Seq<NameField> fields, HashMap<NameField, string> entries);
    internal abstract Option<Seq<(System.Range Slot, Option<int> Rank)>> Parse(NamingStandard standard, string text);
}
