using System.Globalization;
using System.Text;
using MessagePack;
using static LanguageExt.Parsec.Char;

namespace Rasm.Data.Records;

// --- [TYPES] ---------------------------------------------------------------------------

public enum HybridFusion {
    ReciprocalRank,
    WeightedLinear,
}

// --- [MODELS] --------------------------------------------------------------------------

[MessagePackObject(true)]
[UnionTag<SearchTerm.Word>(0), UnionTag<SearchTerm.Phrase>(1), UnionTag<SearchTerm.Field>(2), UnionTag<SearchTerm.Flag>(3), UnionTag<SearchTerm.Negated>(4)]
public closed record SearchTerm(System.Range Span) {
    public sealed record Word(string Text, System.Range Span) : SearchTerm(Span);

    public sealed record Phrase(string Text, System.Range Span) : SearchTerm(Span);

    public sealed record Field(string Name, string Value, System.Range Span) : SearchTerm(Span);

    public sealed record Flag(string Name, System.Range Span) : SearchTerm(Span);

    public sealed record Negated(SearchTerm Inner, System.Range Span) : SearchTerm(Span);
}

public sealed record SearchGrammar(Seq<string> Scopes = default, HashMap<string, string> FieldAliases = default, Seq<string> Flags = default) {
    internal Either<string, SearchTerm> Classified(SearchTerm term)
        => term switch {
            SearchTerm.Word { Text: var text, Span: var span } => (Scopes.Find(scope => StringComparer.OrdinalIgnoreCase.Equals(scope, text)).Map(Left<string, SearchTerm>)
                    || Flags.Find(flag => StringComparer.OrdinalIgnoreCase.Equals(flag, text)).Map(flag => Right<string, SearchTerm>(new SearchTerm.Flag(flag, span))))
                .IfNone(Right<string, SearchTerm>(term)),
            SearchTerm.Field { Name: var name, Value: var value, Span: var span } => toSeq(FieldAliases)
                .Find(alias => StringComparer.OrdinalIgnoreCase.Equals(alias.Key, name))
                .Map(SearchTerm (alias) => new SearchTerm.Field(alias.Value, value, span))
                .IfNone(() => new SearchTerm.Word($"{name}:{value}", span)),
            SearchTerm.Negated { Inner: var inner, Span: var span } => Classified(inner).Map(SearchTerm (held) => new SearchTerm.Negated(held, span)),
            SearchTerm.Phrase or SearchTerm.Flag => term,
        };
}

[MessagePackObject(true)]
public sealed record SearchQuery(string Input, Seq<string> Scopes, Seq<SearchTerm> Terms) {
    private static readonly Parser<string> s_run = Prim.asString(Prim.many1(satisfy(static letter => !char.IsWhiteSpace(letter) && letter is not '"')));
    private static readonly Parser<string> s_quoted = Prim.between(ch('"'), ch('"'), Prim.asString(Prim.many(Prim.either(
        from slash in ch('\\') from escaped in anyChar select escaped,
        noneOf("\"\\")))));
    private static readonly Parser<SearchTerm> s_term = Prim.choice(
        Spanned(s_quoted, static (text, span) => new SearchTerm.Phrase(text, span)),
        Prim.attempt(Spanned(
            from name in Prim.asString(Prim.many1(satisfy(static letter => !char.IsWhiteSpace(letter) && letter is not ('"' or ':'))))
            from colon in ch(':')
            from value in Prim.either(s_quoted, s_run)
            select (Name: name, Value: value),
            static (field, span) => new SearchTerm.Field(field.Name, field.Value, span))),
        Spanned(s_run, static (text, span) => new SearchTerm.Word(text, span)));
    private static readonly Parser<Seq<SearchTerm>> s_terms =
        from lead in spaces
        from terms in Prim.many(
            from term in Prim.either(
                Prim.attempt(Spanned(
                    from dash in ch('-')
                    from single in Prim.notFollowedBy(ch('-'))
                    from inner in s_term
                    select inner,
                    static (inner, span) => new SearchTerm.Negated(inner, span))),
                s_term)
            from gap in spaces
            select term)
        from end in Prim.eof
        select terms;

    public static Fin<SearchQuery> Parse(string input, Option<SearchGrammar> grammar = default)
        => from terms in Prim.parse(s_terms, input).ToEither<Error>(message => Fault.Of(DataReason.Invalid, (Input: input, Message: message))).ToFin()
           from _ in guard<Error>(!terms.IsEmpty, () => Fault.Of(DataReason.Invalid, input))
           let parts = terms.Map(grammar.IfNone(static () => new SearchGrammar()).Classified).PartitionSequence()
           select new SearchQuery(input, parts.Lefts.Distinct(), parts.Rights);

    public Seq<System.Range> Highlight(string text) {
        Seq<(char Folded, int Start, int End)> cells = Folded(text);
        string haystack = string.Concat(cells.Map(static cell => cell.Folded));
        return Terms
            .Choose(static term => term switch {
                SearchTerm.Word { Text: var word } => Some(word),
                SearchTerm.Phrase { Text: var phrase } => Some(phrase),
                SearchTerm.Field { Value: var value } => Some(value),
                SearchTerm.Flag or SearchTerm.Negated => Option<string>.None,
            })
            .Map(static needle => string.Concat(Folded(needle).Map(static cell => cell.Folded)))
            .Filter(static needle => needle.Length > 0)
            .Bind(needle => toSeq(LanguageExt.List.unfold(0, at => haystack.IndexOf(needle, at, StringComparison.Ordinal) switch {
                < 0 => Option<(int, int)>.None,
                var found => Some((found, found + 1)),
            }))
                .Map(found => (cells[found].Start, cells[found + needle.Length - 1].End)))
            .Order()
            .Aggregate(Seq<(int Start, int End)>(), static (merged, next) => merged.Last
                .Filter(last => next.Start <= last.End)
                .Map(last => merged.Init.Add((last.Start, int.Max(last.End, next.End))))
                .IfNone(() => merged.Add(next)))
            .Map(static range => range.Start..range.End);
    }

    private static Parser<SearchTerm> Spanned<TValue>(Parser<TValue> parser, Func<TValue, System.Range, SearchTerm> term)
        => from start in Prim.getIndex
           from value in parser
           from end in Prim.getIndex
           select term(value, start..end);

    private static Seq<(char Folded, int Start, int End)> Folded(string text) {
        Seq<Rune> runes = toSeq(text.EnumerateRunes());
        return runes
            .Zip(runes.Scan(0, static (offset, rune) => offset + rune.Utf16SequenceLength), static (rune, start) => (Rune: rune, Start: start))
            .Bind(static cell => toSeq(cell.Rune.ToString().Normalize(NormalizationForm.FormKD).EnumerateRunes())
                .Filter(static part => Rune.GetUnicodeCategory(part) is not UnicodeCategory.NonSpacingMark)
                .Bind(static part => toSeq(Rune.ToLowerInvariant(part).ToString()))
                .Map(letter => (letter, cell.Start, cell.Start + cell.Rune.Utf16SequenceLength)))
            .Strict();
    }
}

[MessagePackObject(true)]
[UnionTag<SearchMode.Lexical>(0), UnionTag<SearchMode.Vector>(1), UnionTag<SearchMode.Hybrid>(2)]
public closed record SearchMode {
    public sealed record Lexical(SearchQuery Query) : SearchMode;

    public sealed record Vector(ReadOnlyMemory<float> Query) : SearchMode;

    public sealed record Hybrid(SearchQuery Query, ReadOnlyMemory<float> Embedding, double VectorWeight, HybridFusion Fusion) : SearchMode;
}

[MessagePackObject(true)]
public sealed record Hit<T>(T Value, double Score, Seq<(string Field, Seq<System.Range> Spans)> Highlights) where T : class;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SearchIndex {
    public static Op<Seq<Hit<T>>> Query<T>(SearchMode mode, int limit, Option<Filter<T>> filter = default) where T : class
        => (Fault.Unless(limit >= 1, DataReason.Invalid, (Row: typeof(T), Limit: limit)),
                Fault.Unless(mode is not (SearchMode.Vector { Query.IsEmpty: true } or SearchMode.Hybrid { Embedding.IsEmpty: true }), DataReason.Invalid, (Row: typeof(T), Mode: mode)))
            .Apply(static (_, _) => unit)
            .As()
            .Hooked<Seq<Hit<T>>>(true, (target, _) => target.QueryIndex(mode, filter, limit));

    public static Op<Unit> Rebuild<T>() where T : class => new Planned<Unit>(true, static (target, _) => target.RebuildIndex<T>());
}
