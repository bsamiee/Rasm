using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;
using static LanguageExt.Parsec.Char;

namespace Rasm.Data.Records;

// --- [TYPES] ---------------------------------------------------------------------------

public enum HybridFusion {
    ReciprocalRank,
    WeightedLinear,
}

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record SearchTerm(System.Range Span) {
    public sealed record Word(string Text, System.Range Span) : SearchTerm(Span);

    public sealed record Phrase(string Text, System.Range Span) : SearchTerm(Span);

    public sealed record Field(string Name, string Value, System.Range Span, CompareOp Op = CompareOp.Eq) : SearchTerm(Span);

    public sealed record Flag(string Name, System.Range Span) : SearchTerm(Span);

    public sealed record Negated(SearchTerm Inner, System.Range Span) : SearchTerm(Span);

    internal bool IsBlank
        => this switch {
            Word { Text: var text } => string.IsNullOrWhiteSpace(text),
            Phrase { Text: var text } => string.IsNullOrWhiteSpace(text),
            Negated { Inner.IsBlank: var blank } => blank,
            Field or Flag => false,
        };

    internal Fin<Either<Filter<T>, SearchTerm>> Lowered<T>() where T : class
        => this switch {
            Word or Phrase => Right<Filter<T>, SearchTerm>(this),
            Field { Name: var name, Value: var value, Op: var op } => ColumnRef<T>.Named(name)
                .Map(column => Left<Filter<T>, SearchTerm>(new Filter<T>.Compare(column, op, new FilterValue.Text(value)))),
            Flag { Name: var name } => ColumnRef<T>.Named(name)
                .Map(static column => Left<Filter<T>, SearchTerm>(new Filter<T>.Compare(column, CompareOp.Eq, new FilterValue.Flag(Value: true)))),
            Negated { Inner: var inner, Span: var span } => inner.Lowered<T>().Map(lowered => lowered.Match(
                Left: static filter => Left<Filter<T>, SearchTerm>(!filter),
                Right: text => Right<Filter<T>, SearchTerm>(new Negated(text, span)))),
        };
}

public sealed record SearchGrammar(Seq<string> Scopes = default, HashMap<string, string> FieldAliases = default, Seq<string> Flags = default) {
    internal Either<string, SearchTerm> Classified(string input, SearchTerm term)
        => term switch {
            SearchTerm.Word { Text: var text, Span: var span } => (Scopes.Find(scope => StringComparer.OrdinalIgnoreCase.Equals(scope, text)).Map(Left<string, SearchTerm>)
                    || Flags.Find(flag => StringComparer.OrdinalIgnoreCase.Equals(flag, text)).Map(flag => Right<string, SearchTerm>(new SearchTerm.Flag(flag, span))))
                .IfNone(Right<string, SearchTerm>(term)),
            SearchTerm.Field { Name: var name, Span: var span } field => FieldAliases.AsIterable()
                .Find(alias => StringComparer.OrdinalIgnoreCase.Equals(alias.Key, name))
                .Map(SearchTerm (alias) => field with { Name = alias.Value })
                .IfNone(() => new SearchTerm.Word(input[span], span)),
            SearchTerm.Negated { Inner: var inner, Span: var span } => new SearchTerm.Negated(Classified(input, inner).IfLeft(inner), span),
            SearchTerm.Phrase or SearchTerm.Flag => term,
        };
}

public sealed partial record SearchQuery(string Input, Seq<string> Scopes, Seq<SearchTerm> Terms) {
    private static readonly Parser<string> s_run = Prim.asString(Prim.many1(satisfy(static letter => !char.IsWhiteSpace(letter) && letter is not '"')));
    private static readonly Parser<string> s_quoted =
        from open in ch('"')
        from text in Prim.asString(Prim.many(Prim.either(Prim.attempt(from slash in ch('\\') from escaped in anyChar select escaped), noneOf("\""))))
        from close in Prim.either(from quote in ch('"') select unit, Prim.eof)
        select text;
    private static readonly Parser<CompareOp> s_relation = Prim.choice(
        Seq((Mark: ">=", Op: CompareOp.Ge), (Mark: "<=", Op: CompareOp.Le), (Mark: ">", Op: CompareOp.Gt), (Mark: "<", Op: CompareOp.Lt))
            .Map(static relation => Prim.attempt(from mark in str(relation.Mark) select relation.Op))
            .Add(Prim.result(CompareOp.Eq)));
    private static readonly Parser<SearchTerm> s_term = Prim.choice(
        Spanned(s_quoted, static (text, span) => new SearchTerm.Phrase(text, span)),
        Spanned(
            from name in Prim.asString(Prim.many1(satisfy(static letter => !char.IsWhiteSpace(letter) && letter is not ('"' or ':'))))
            from colon in ch(':')
            from relation in s_relation
            from value in Prim.either<(CompareOp Op, string Value)>(
                from text in s_quoted select (Op: relation, Value: text),
                from text in s_run
                select (relation, text) switch {
                    (CompareOp.Eq, ['*', .. { Length: > 0 } inner, '*']) => (CompareOp.Contains, inner),
                    (CompareOp.Eq, [.. { Length: > 0 } head, '*']) => (CompareOp.StartsWith, head),
                    (CompareOp.Eq, ['*', .. { Length: > 0 } tail]) => (CompareOp.EndsWith, tail),
                    _ => (relation, text),
                })
            select (Name: name, value.Op, value.Value),
            static (field, span) => new SearchTerm.Field(field.Name, field.Value, span, field.Op)),
        Spanned(s_run, static (text, span) => new SearchTerm.Word(text, span)));
    private static readonly Parser<Seq<SearchTerm>> s_terms =
        from lead in spaces
        from terms in Prim.many(
            from term in Prim.either(
                Spanned(
                    from dash in ch('-')
                    from single in Prim.notFollowedBy(ch('-'))
                    from inner in s_term
                    select inner,
                    static (inner, span) => new SearchTerm.Negated(inner, span)),
                s_term)
            from gap in spaces
            select term)
        from end in Prim.eof
        select terms;

    [GeneratedRegex(@"[\p{L}\p{N}]+")]
    private static partial Regex Token { get; }

    public static Fin<SearchQuery> Parse(string input, Option<SearchGrammar> grammar = default)
        => from terms in Prim.parse(s_terms, input).ToEither<Error>(message => Fault.Of(DataReason.Invalid, (Input: input, Message: message))).ToFin()
           let rules = grammar.IfNone(static () => new SearchGrammar())
           let parts = terms
               .Filter(static term => !term.IsBlank)
               .Map(term => rules.Classified(input, term))
               .PartitionSequence()
           from _ in guard<Error>(!parts.Lefts.IsEmpty || !parts.Rights.IsEmpty, () => Fault.Of(DataReason.Invalid, input))
           select new SearchQuery(input, parts.Lefts.Distinct(), parts.Rights);

    internal Seq<(string Text, bool IsPhrase, bool IsExcluded)> Lexemes => Terms.Bind(Lexed);

    public Seq<System.Range> Highlight(string text) => Highlighter(Lexemes)(text);

    internal static Func<string, Seq<System.Range>> Highlighter(Seq<(string Text, bool IsPhrase, bool IsExcluded)> lexemes) {
        Seq<Seq<string>> patterns = lexemes
            .Filter(static lexeme => !lexeme.IsExcluded)
            .Map(static lexeme => lexeme.Text)
            .Distinct()
            .Map(static text => Tokens(text).Map(static token => token.Text).Strict())
            .Filter(static pattern => !pattern.IsEmpty)
            .Strict();
        return text => {
            Seq<(string Text, int Start, int End)> tokens = Tokens(text);
            return patterns
                .Bind(pattern => toSeq(Enumerable.Range(0, int.Max(0, tokens.Count - pattern.Count + 1)))
                    .Filter(at => pattern.Map((token, offset) => tokens[at + offset].Text.StartsWith(token, StringComparison.Ordinal)).ForAll(static matched => matched))
                    .Map(at => (tokens[at].Start, tokens[at + pattern.Count - 1].End)))
                .Order()
                .Aggregate(Seq<(int Start, int End)>(), static (merged, next) => merged.Last
                    .Filter(last => next.Start <= last.End)
                    .Map(last => merged.Init.Add((last.Start, int.Max(last.End, next.End))))
                    .IfNone(() => merged.Add(next)))
                .Map(static range => range.Start..range.End);
        };
    }

    internal Fin<(SearchQuery Text, Seq<Filter<T>> Where)> Lowered<T>() where T : class
        => from parts in Terms.Traverse(static term => term.Lowered<T>()).As().Map(static lowered => lowered.PartitionSequence())
           from _ in guard<Error>(
               parts.Rights.Exists(static term => term is SearchTerm.Word or SearchTerm.Phrase),
               () => Fault.Of(DataReason.Invalid, (Row: typeof(T), Query: Input)))
           select (Text: this with { Terms = parts.Rights }, Where: parts.Lefts);

    private static Seq<(string Text, bool IsPhrase, bool IsExcluded)> Lexed(SearchTerm term)
        => term switch {
            SearchTerm.Word { Text: var word } => [(word, false, false)],
            SearchTerm.Phrase { Text: var phrase } => [(phrase, true, false)],
            SearchTerm.Negated { Inner: var inner } => Lexed(inner).Map(static held => held with { IsExcluded = !held.IsExcluded }),
            SearchTerm.Field or SearchTerm.Flag => [],
        };

    private static Parser<SearchTerm> Spanned<TValue>(Parser<TValue> parser, Func<TValue, System.Range, SearchTerm> term)
        => Prim.attempt(
            from start in Prim.getIndex
            from value in parser
            from end in Prim.getIndex
            select term(value, start..end));

    private static Seq<(string Text, int Start, int End)> Tokens(string text) {
        Seq<(char Folded, int Start, int End)> cells = Folded(text);
        return toSeq(Token.Matches(string.Concat(cells.Map(static cell => cell.Folded))))
            .Map(match => (Text: match.Value, cells[match.Index].Start, cells[match.Index + match.Length - 1].End))
            .Strict();
    }

    private static Seq<(char Folded, int Start, int End)> Folded(string text) {
        Seq<Rune> runes = toSeq(text.EnumerateRunes()).Strict();
        return runes
            .Zip(runes.Scan(0, static (offset, rune) => offset + rune.Utf16SequenceLength), static (rune, start) => (Rune: rune, Start: start))
            .Bind(static cell => toSeq(cell.Rune.ToString().Normalize(NormalizationForm.FormKD).EnumerateRunes())
                .Filter(static part => Rune.GetUnicodeCategory(part) is not UnicodeCategory.NonSpacingMark)
                .Bind(static part => toSeq(Rune.ToLowerInvariant(part).ToString()))
                .Map(letter => (letter, cell.Start, cell.Start + cell.Rune.Utf16SequenceLength)))
            .Strict();
    }
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record SearchMode {
    public sealed record Lexical(SearchQuery Query) : SearchMode;

    public sealed record Vector(ReadOnlyMemory<float> Query) : SearchMode;

    public sealed record Hybrid(SearchQuery Query, ReadOnlyMemory<float> Embedding, double VectorWeight, HybridFusion Fusion) : SearchMode {
        public int RankConstant { get; init; } = 60;
    }

    internal Fin<(SearchMode Mode, Seq<Filter<T>> Where)> Lowered<T>() where T : class
        => this switch {
            Lexical { Query: var query } => query.Lowered<T>().Map(static lowered => (Mode: (SearchMode)new Lexical(lowered.Text), lowered.Where)),
            Vector { Query: var embedding } => Embedded(embedding).Map(_ => (Mode: this, Where: Seq<Filter<T>>())),
            Hybrid { Query: var query, Embedding: var embedding, VectorWeight: var weight } hybrid => (
                    query.Lowered<T>(),
                    Embedded(embedding),
                    Fault.Unless(weight is >= 0d and <= 1d, DataReason.Invalid, (Member: nameof(Hybrid.VectorWeight), Value: weight)),
                    Fault.Unless(hybrid.Fusion is HybridFusion.WeightedLinear || hybrid.RankConstant >= 0, DataReason.Invalid, hybrid.RankConstant))
                .Apply((lowered, _, _, _) => (Mode: (SearchMode)(hybrid with { Query = lowered.Text }), lowered.Where))
                .As(),
        };

    internal Option<SearchQuery> Words
        => this switch {
            Lexical { Query: var query } => Some(query),
            Hybrid { Query: var query } => Some(query),
            Vector => None,
        };

    internal Option<ReadOnlyMemory<float>> Nearest
        => this switch {
            Vector { Query: var embedding } => Some(embedding),
            Hybrid { Embedding: var embedding } => Some(embedding),
            Lexical => None,
        };

    internal Seq<(TId Row, double Score)> Ranked<TId>(Seq<(TId Row, double Score)> lexical, Seq<(TId Row, double Score)> nearest, int limit) where TId : notnull
        => toSeq((this switch {
            Lexical => lexical,
            Vector => nearest,
            Hybrid { VectorWeight: var weight, Fusion: var fusion, RankConstant: var k } => toSeq((fusion switch {
                    HybridFusion.ReciprocalRank => lexical.Map((hit, offset) => (hit.Row, Score: (1d - weight) / (k + 1d + offset)))
                        + nearest.Map((hit, offset) => (hit.Row, Score: weight / (k + 1d + offset))),
                    HybridFusion.WeightedLinear => (lexical.Fold(0d, static (most, hit) => double.Max(most, hit.Score)) is > 0d and var peak
                            ? lexical.Map(hit => (hit.Row, Score: (1d - weight) * hit.Score / peak))
                            : lexical.Map(static hit => (hit.Row, Score: 0d)))
                        + nearest.Map(hit => (hit.Row, Score: weight * hit.Score)),
                })
                    .AggregateBy(static hit => hit.Row, 0d, static (sum, hit) => sum + hit.Score))
                .Map(static total => (Row: total.Key, Score: total.Value)),
        }).OrderByDescending(static hit => hit.Score).Take(limit)).Strict();

    private static Fin<Unit> Embedded(ReadOnlyMemory<float> embedding)
        => Fault.Unless(
            !embedding.IsEmpty && !embedding.Span.ContainsAnyExceptInRange(float.MinValue, float.MaxValue),
            DataReason.Invalid,
            (Mode: typeof(SearchMode), Dimensions: embedding.Length));
}

public sealed record Hit<T>(T Value, double Score, Seq<(string Field, Seq<System.Range> Spans)> Highlights) where T : class;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SearchIndex {
    public static Operation<Seq<Hit<T>>> Query<T>(SearchMode mode, int limit, Option<Filter<T>> filter = default) where T : class
        => (Fault.Unless(limit >= 1, DataReason.Invalid, (Row: typeof(T), Limit: limit)), mode.Lowered<T>())
            .Apply((_, lowered) => (lowered.Mode, Where: lowered.Where.Fold(filter, static (held, term) => Some(held.Map(prior => prior & term).IfNone(term)))))
            .As()
            .Reading((target, query) => target.QueryIndex(query.Mode, query.Where, limit));

    public static double Similarity(VectorMetric metric, double distance)
        => metric switch {
            VectorMetric.Cosine => 1d - distance,
            VectorMetric.L2 => 1d / (1d + distance),
            VectorMetric.InnerProduct => -distance,
        };

    public static Operation<Unit> Rebuild<T>() where T : class => Operation.Write(Replay.Idempotent, static target => target.RebuildIndex<T>());
}
