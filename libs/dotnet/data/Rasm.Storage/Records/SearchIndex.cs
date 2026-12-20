using System.Collections.Generic;
using System.Globalization;
using System.Text;
using static LanguageExt.Parsec.Char;

namespace Rasm.Storage.Records;

// --- [TYPES] ---------------------------------------------------------------------------

public enum HybridFusion {
    ReciprocalRank,
    WeightedLinear,
}

public enum HybridNormalization {
    MaxScore,
    MinMax,
}

public enum VectorSearchMode {
    Approximate,
    Exact,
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
            Field { Name: var name, Value: var value, Op: var op } =>
                from column in ColumnRef<T>.SearchNamed(name)
                from parsed in column.ParseValue(value)
                from supported in Fault.Unless(
                    column.Supports(op),
                    StorageReason.Invalid,
                    (Row: typeof(T), Column: column.MemberName, Op: op, Value: value))
                select Left<Filter<T>, SearchTerm>(new Filter<T>.Compare(column, op, parsed)),
            Flag { Name: var name } =>
                from column in ColumnRef<T>.SearchNamed(name)
                from boolean in Fault.Unless(column.Leaf == typeof(bool), StorageReason.Invalid, (Row: typeof(T), Column: column.MemberName, Flag: name))
                select Left<Filter<T>, SearchTerm>(new Filter<T>.Compare(column, CompareOp.Eq, new FilterValue.Flag(Value: true))),
            Negated { Inner: var inner, Span: var span } => inner.Lowered<T>().Map(lowered => lowered.Match(
                Left: static filter => Left<Filter<T>, SearchTerm>(!filter),
                Right: text => new Negated(text, span))),
        };
}

public sealed record SearchGrammar(Seq<string> Scopes = default, HashMap<string, string> FieldAliases = default, Seq<string> Flags = default) {
    internal Either<string, SearchTerm> Classified(string input, SearchTerm term)
        => term switch {
            SearchTerm.Word { Text: var text, Span: var span } => (Scopes.Find(scope => StringComparer.OrdinalIgnoreCase.Equals(scope, text)).Map(Left<string, SearchTerm>)
                    || Flags.Find(flag => StringComparer.OrdinalIgnoreCase.Equals(flag, text)).Map(flag => Right<string, SearchTerm>(new SearchTerm.Flag(flag, span))))
                .IfNone(term),
            SearchTerm.Field { Name: var name, Span: var span } field => FieldAliases.AsIterable()
                .Find(alias => StringComparer.OrdinalIgnoreCase.Equals(alias.Key, name))
                .Map(SearchTerm (alias) => field with { Name = alias.Value })
                .IfNone(() => name is [var first, ..] && (char.IsLetter(first) || first is '_')
                        && name.All(static ch => char.IsLetterOrDigit(ch) || ch is '_')
                        && !(field.Op is CompareOp.Eq && field.Value.StartsWith("//", StringComparison.Ordinal))
                    ? field
                    : new SearchTerm.Word(input[span], span)),
            SearchTerm.Negated { Inner: var inner, Span: var span } => new SearchTerm.Negated(Classified(input, inner).IfLeft(inner), span),
            SearchTerm.Phrase or SearchTerm.Flag => term,
        };
}

public sealed record SearchQuery(string Input, Seq<string> Scopes, Seq<SearchTerm> Terms) {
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

    public static Fin<SearchQuery> Parse(string input, Option<SearchGrammar> grammar = default)
        => from terms in Prim.parse(s_terms, input).ToEither<Error>(message => Fault.Of(StorageReason.Invalid, (Input: input, Message: message))).ToFin()
           let rules = grammar.IfNone(static () => new SearchGrammar())
           let parts = terms
               .Filter(static term => !term.IsBlank)
               .Map(term => rules.Classified(input, term))
               .PartitionSequence()
           from _ in guard<Error>(!parts.Lefts.IsEmpty || !parts.Rights.IsEmpty, () => Fault.Of(StorageReason.Invalid, input))
           select new SearchQuery(input, parts.Lefts.Distinct(), parts.Rights);

    internal Seq<(string Text, bool IsPhrase, bool IsExcluded)> Lexemes => Terms.Bind(Lexed);

    public Seq<System.Range> Highlight(string text) => Highlighter(Lexemes)(text);

    internal static Func<string, Seq<System.Range>> Highlighter(Seq<(string Text, bool IsPhrase, bool IsExcluded)> lexemes) {
        Seq<Seq<string>> patterns = lexemes
            .Filter(static lexeme => !lexeme.IsExcluded)
            .Map(static lexeme => Tokens(lexeme.Text).Map(static token => token.Text).Strict())
            .Filter(static pattern => !pattern.IsEmpty)
            .Distinct()
            .Strict();
        return patterns.IsEmpty ? static _ => [] : Highlight;

        Seq<System.Range> Highlight(string text) {
            (string Text, int Start, int End)[] tokens = [.. Tokens(text)];
            IEnumerable<(int Start, int End)> matches = Enumerable.Range(0, tokens.Length)
                .SelectMany(at => patterns.AsEnumerable()
                    .Where(pattern => pattern.Count <= tokens.Length - at && pattern.AsEnumerable().Index()
                        .All(item => tokens[at + item.Index].Text.StartsWith(item.Item, StringComparison.Ordinal)))
                    .Select(pattern => (tokens[at].Start, tokens[at + pattern.Count - 1].End)));
            (Seq<System.Range> done, Option<(int Start, int End)> active) = matches.Aggregate(
                (Done: Seq<System.Range>(), Active: Option<(int Start, int End)>.None),
                static (held, next) => held.Active.Match(
                    Some: last => next.Start <= last.End
                        ? (held.Done, Some((last.Start, int.Max(last.End, next.End))))
                        : (held.Done.Add(last.Start..last.End), Some(next)),
                    None: () => (held.Done, Some(next))));
            return active.Fold(done, static (held, last) => held.Add(last.Start..last.End));
        }
    }

    internal Fin<(SearchQuery Text, Seq<Filter<T>> Where)> Lowered<T>() where T : class
        => from parts in Terms.Traverse(static term => term.Lowered<T>()).As().Map(static lowered => lowered.PartitionSequence())
           let hasPositiveText = parts.Rights.Bind(Lexed).Exists(static term => !term.IsExcluded)
           let valid = parts.Rights.IsEmpty ? !parts.Lefts.IsEmpty : hasPositiveText
           from _ in guard<Error>(valid, () => Fault.Of(StorageReason.Invalid, (Row: typeof(T), Query: Input)))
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

    private static Seq<(string Text, int Start, int End)> Tokens(ReadOnlySpan<char> text) {
        Seq<(string Text, int Start, int End)> tokens = [];
        StringBuilder word = new();
        Span<char> encoded = stackalloc char[2];
        int start = 0;
        for (int offset = 0; offset < text.Length;) {
            int next = offset + StringInfo.GetNextTextElementLength(text[offset..]);
            int previousLength = word.Length;
            foreach (Rune rune in text[offset..next].EnumerateRunes()) {
                if (rune.IsAscii) {
                    if (Rune.IsLetter(rune) || Rune.IsNumber(rune))
                        _ = word.Append(char.ToLowerInvariant((char)rune.Value));
                } else if (Rune.GetUnicodeCategory(rune) is not UnicodeCategory.NonSpacingMark) {
                    foreach (Rune part in rune.ToString().Normalize(NormalizationForm.FormKD).EnumerateRunes())
                        if (Rune.IsLetter(part) || Rune.IsNumber(part))
                            _ = word.Append(encoded[..Rune.ToLowerInvariant(part).EncodeToUtf16(encoded)]);
                }
            }

            if (previousLength is 0) {
                start = offset;
            } else if (word.Length == previousLength) {
                tokens = tokens.Add((word.ToString(), start, offset));
                _ = word.Clear();
            }

            offset = next;
        }

        return word.Length is 0 ? tokens : tokens.Add((word.ToString(), start, text.Length));
    }
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record SearchMode {
    public sealed record Lexical(SearchQuery Query) : SearchMode;

    public sealed record Vector(ReadOnlyMemory<float> Query) : SearchMode {
        public VectorSearchMode Search { get; init; } = VectorSearchMode.Approximate;

        public Option<int> Candidates { get; init; }
    }

    public sealed record Hybrid(SearchQuery Query, ReadOnlyMemory<float> Embedding, double VectorWeight, HybridFusion Fusion) : SearchMode {
        public int RankConstant { get; init; } = 60;

        public HybridNormalization Normalization { get; init; } = HybridNormalization.MaxScore;

        public VectorSearchMode Search { get; init; } = VectorSearchMode.Approximate;

        public Option<int> Candidates { get; init; }

        internal Fin<Unit> ValidatedFusion
            => Fault.Unless(
                Enum.IsDefined(Fusion)
                    && Enum.IsDefined(Normalization)
                    && VectorWeight is >= 0d and <= 1d
                    && (Fusion is HybridFusion.WeightedLinear || RankConstant >= 0),
                StorageReason.Invalid,
                this);
    }

    internal Fin<(SearchMode Mode, Seq<Filter<T>> Where)> Lowered<T>() where T : class
        => this switch {
            Lexical { Query: var query } => query.Lowered<T>().Map(static lowered => (Mode: (SearchMode)new Lexical(lowered.Text), lowered.Where)),
            Vector { Query: var embedding, Search: var search, Candidates: var candidates } => (
                    Embedded(embedding),
                    Fault.Unless(Enum.IsDefined(search) && candidates.ForAll(static count => count >= 1), StorageReason.Invalid, (Search: search, Candidates: candidates)))
                .Apply((_, _) => (Mode: this, Where: Seq<Filter<T>>()))
                .As(),
            Hybrid { Query: var query, Embedding: var embedding } hybrid => (
                    query.Lowered<T>(),
                    Embedded(embedding),
                    hybrid.ValidatedFusion,
                    Fault.Unless(Enum.IsDefined(hybrid.Search) && hybrid.Candidates.ForAll(static count => count >= 1), StorageReason.Invalid, hybrid))
                .Apply((lowered, _, _, _) => (Mode: (SearchMode)(hybrid with { Query = lowered.Text }), lowered.Where))
                .As(),
        };

    internal Option<SearchQuery> Words
        => this switch {
            Lexical { Query: var query } => Some(query),
            Hybrid { Query: var query } => Some(query),
            Vector => None,
        };

    public Option<ReadOnlyMemory<float>> Nearest
        => this switch {
            Vector { Query: var embedding } => Some(embedding),
            Hybrid { Embedding: var embedding } => Some(embedding),
            Lexical => None,
        };

    public VectorSearchMode VectorSearch
        => this switch {
            Vector { Search: var search } => search,
            Hybrid { Search: var search } => search,
            Lexical => VectorSearchMode.Approximate,
        };

    internal int CandidateDepth(int limit)
        => this switch {
            Vector { Candidates: var candidates } => int.Max(limit, candidates.IfNone(limit)),
            Hybrid { Candidates: var candidates } => int.Max(limit, candidates.IfNone(int.CreateSaturating(limit * 4L))),
            Lexical => limit,
        };

    private static Fin<Unit> Embedded(ReadOnlyMemory<float> embedding)
        => Fault.Unless(
            !embedding.IsEmpty && !embedding.Span.ContainsAnyExceptInRange(float.MinValue, float.MaxValue),
            StorageReason.Invalid,
            (Mode: typeof(SearchMode), Dimensions: embedding.Length));
}

public sealed record Hit<T>(T Value, double Score, Seq<(string Field, Seq<System.Range> Spans)> Highlights) where T : class;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SearchIndex {
    public static Operation<Seq<Hit<T>>> Query<T>(SearchMode mode, int limit, Option<Filter<T>> filter = default) where T : class
        => (Fault.Unless(limit >= 1, StorageReason.Invalid, (Row: typeof(T), Limit: limit)), mode.Lowered<T>())
            .Apply((_, lowered) => (lowered.Mode, Where: lowered.Where.Fold(filter, static (held, term) => Some(held.Map(prior => prior & term).IfNone(term)))))
            .As()
            .Reading((target, query) => target.QueryIndex(query.Mode, query.Where, limit));

    internal static Fin<Unit> ValidateFusion(SearchMode mode, Option<VectorMetric> vectorMetric)
        => mode is SearchMode.Hybrid { Fusion: HybridFusion.WeightedLinear, Normalization: HybridNormalization.MaxScore }
            && vectorMetric.Exists(static metric => metric is VectorMetric.InnerProduct)
            ? Fault.Of(StorageReason.Unsupported, (Fusion: HybridFusion.WeightedLinear, Normalization: HybridNormalization.MaxScore, Metric: VectorMetric.InnerProduct))
            : unit;

    public static Fin<Seq<(TId Row, double Score)>> Fuse<TId>(SearchMode mode, Seq<(TId Row, double Score)> lexical, Seq<(TId Row, double Score)> nearest, int limit,
        Option<VectorMetric> vectorMetric = default, IComparer<TId>? tieBreaker = null) where TId : notnull {
        return from valid in Fault.Unless(limit >= 1, StorageReason.Invalid, (Mode: mode.GetType(), Limit: limit))
               from fusion in mode is SearchMode.Hybrid hybrid ? hybrid.ValidatedFusion : unit
               from supported in ValidateFusion(mode, vectorMetric)
               select Ranked();

        Seq<(TId Row, double Score)> Ranked() {
            IComparer<TId>? resolved = tieBreaker
                ?? (typeof(IComparable<TId>).IsAssignableFrom(typeof(TId)) || typeof(IComparable).IsAssignableFrom(typeof(TId)) ? Comparer<TId>.Default : null);
            Seq<(TId Row, double Score)> combined = mode switch {
                SearchMode.Lexical => lexical,
                SearchMode.Vector => nearest,
                SearchMode.Hybrid hybrid => toSeq((Weighted(lexical, 1d - hybrid.VectorWeight, hybrid, lexicalSource: true)
                        + Weighted(nearest, hybrid.VectorWeight, hybrid, lexicalSource: false))
                    .AggregateBy(static hit => hit.Row, 0d, static (sum, hit) => sum + hit.Score))
                    .Map(static total => (Row: total.Key, Score: total.Value)),
            };
            IOrderedEnumerable<(TId Row, double Score)> scores = combined.AsEnumerable().OrderByDescending(static hit => hit.Score);
            return toSeq((resolved is null ? scores : scores.ThenBy(static hit => hit.Row, resolved)).Take(limit)).Strict();
        }

        static Seq<(TId Row, double Score)> Weighted(Seq<(TId Row, double Score)> hits, double weight, SearchMode.Hybrid hybrid, bool lexicalSource)
            => (hybrid.Fusion, hybrid.Normalization, lexicalSource) switch {
                (HybridFusion.ReciprocalRank, _, _) => hits.Map((hit, index) => (hit.Row, weight / (hybrid.RankConstant + 1d + index))),
                (HybridFusion.WeightedLinear, HybridNormalization.MaxScore, true) => PeakWeighted(hits, weight),
                (HybridFusion.WeightedLinear, HybridNormalization.MaxScore, false) => hits.Map(hit => (hit.Row, weight * hit.Score)),
                (HybridFusion.WeightedLinear, HybridNormalization.MinMax, _) => RangeWeighted(hits, weight, lexicalSource),
            };

        static Seq<(TId Row, double Score)> PeakWeighted(Seq<(TId Row, double Score)> hits, double weight) {
            double peak = hits.Fold(0d, static (maximum, hit) => double.Max(maximum, hit.Score));
            return hits.Map(hit => (hit.Row, peak > 0d ? weight * hit.Score / peak : 0d));
        }

        static Seq<(TId Row, double Score)> RangeWeighted(Seq<(TId Row, double Score)> hits, double weight, bool floorZero) {
            (double min, double max) = hits.Fold((Min: double.PositiveInfinity, Max: double.NegativeInfinity),
                static (bounds, hit) => (Min: double.Min(bounds.Min, hit.Score), Max: double.Max(bounds.Max, hit.Score)));
            double span = max - min;
            return hits.Map(hit => (hit.Row, weight * (span > 0d ? (hit.Score - min) / span : floorZero && hit.Score <= 0d ? 0d : 1d)));
        }
    }

    public static double Similarity(VectorMetric metric, double distance)
        => metric switch {
            VectorMetric.Cosine => 1d - distance,
            VectorMetric.L2 => 1d / (1d + distance),
            VectorMetric.InnerProduct => -distance,
        };

    public static Operation<Unit> Rebuild<T>() where T : class => Operation.Write(Replay.Idempotent, static target => target.RebuildIndex<T>());
}
