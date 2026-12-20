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
                    parsed.Supports(op) && !(op.IsTextual && column.Member.PropertyType != typeof(string)),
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
    internal Either<string, SearchTerm> Classified(string input, SearchTerm term) {
        return term switch {
            SearchTerm.Word { Text: var text, Span: var span } => (Scopes.Find(scope => StringComparer.OrdinalIgnoreCase.Equals(scope, text)).Map(Left<string, SearchTerm>)
                    || Flags.Find(flag => StringComparer.OrdinalIgnoreCase.Equals(flag, text)).Map(flag => Right<string, SearchTerm>(new SearchTerm.Flag(flag, span))))
                .IfNone(term),
            SearchTerm.Field { Name: var name, Span: var span } field => FieldAliases.AsIterable()
                .Find(alias => StringComparer.OrdinalIgnoreCase.Equals(alias.Key, name))
                .Map(SearchTerm (alias) => field with { Name = alias.Value })
                .IfNone(() => IsFieldIdentifier(name) && !(field.Op is CompareOp.Eq && field.Value.StartsWith("//", StringComparison.Ordinal))
                    ? field
                    : new SearchTerm.Word(input[span], span)),
            SearchTerm.Negated { Inner: var inner, Span: var span } => new SearchTerm.Negated(Classified(input, inner).IfLeft(inner), span),
            SearchTerm.Phrase or SearchTerm.Flag => term,
        };

        static bool IsFieldIdentifier(ReadOnlySpan<char> name) {
            if (name.IsEmpty || (!char.IsLetter(name[0]) && name[0] is not '_'))
                return false;
            foreach (char ch in name[1..])
                if (!char.IsLetterOrDigit(ch) && ch is not '_')
                    return false;
            return true;
        }
    }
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
            .Map(static lexeme => lexeme.Text)
            .Distinct()
            .Map(static text => Tokens(text.AsSpan()).Map(static token => token.Text).Strict())
            .Filter(static pattern => !pattern.IsEmpty)
            .Strict();
        return text => {
            if (patterns.IsEmpty)
                return [];
            Seq<(string Text, int Start, int End)> tokens = Tokens(text.AsSpan());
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
           let hasPositiveText = parts.Rights.Exists(static term => term is SearchTerm.Word or SearchTerm.Phrase)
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
        Seq<(string Text, int Start, int End)> found = [];
        StringBuilder buffer = new();
        Span<char> encoded = stackalloc char[2];
        int wordStart = -1;
        int wordEnd = -1;
        int offset = 0;
        while (offset < text.Length) {
            int length = StringInfo.GetNextTextElementLength(text[offset..]);
            int elementEnd = offset + length;
            ReadOnlySpan<char> element = text.Slice(offset, length);
            bool hasWord = false;
            if (length is 1 && char.IsAscii(element[0])) {
                char letter = element[0];
                if (char.IsAsciiLetterOrDigit(letter)) {
                    hasWord = true;
                    if (wordStart < 0)
                        wordStart = offset;
                    _ = buffer.Append(char.ToLowerInvariant(letter));
                    wordEnd = elementEnd;
                }
            } else {
                foreach (Rune rune in element.EnumerateRunes()) {
                    if (rune.IsAscii) {
                        if (Rune.IsLetter(rune) || Rune.IsNumber(rune)) {
                            hasWord = true;
                            if (wordStart < 0)
                                wordStart = offset;
                            _ = buffer.Append(char.ToLowerInvariant((char)rune.Value));
                            wordEnd = elementEnd;
                        }
                    } else if (Rune.GetUnicodeCategory(rune) is not UnicodeCategory.NonSpacingMark) {
                        string decomposed = rune.ToString().Normalize(NormalizationForm.FormKD);
                        foreach (Rune part in decomposed.EnumerateRunes()) {
                            if (Rune.GetUnicodeCategory(part) is UnicodeCategory.NonSpacingMark)
                                continue;
                            if (Rune.IsLetter(part) || Rune.IsNumber(part)) {
                                hasWord = true;
                                if (wordStart < 0)
                                    wordStart = offset;
                                int written = Rune.ToLowerInvariant(part).EncodeToUtf16(encoded);
                                _ = buffer.Append(encoded[..written]);
                                wordEnd = elementEnd;
                            }
                        }
                    }
                }
            }

            if (!hasWord && buffer.Length > 0) {
                found = found.Add((buffer.ToString(), wordStart, wordEnd));
                _ = buffer.Clear();
                wordStart = -1;
                wordEnd = -1;
            }

            offset = elementEnd;
        }

        if (buffer.Length > 0)
            found = found.Add((buffer.ToString(), wordStart, wordEnd));
        return found;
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
    }

    internal Fin<(SearchMode Mode, Seq<Filter<T>> Where)> Lowered<T>() where T : class
        => this switch {
            Lexical { Query: var query } => query.Lowered<T>().Map(static lowered => (Mode: (SearchMode)new Lexical(lowered.Text), lowered.Where)),
            Vector { Query: var embedding, Search: var search, Candidates: var candidates } => (
                    Embedded(embedding),
                    Fault.Unless(Enum.IsDefined(search) && candidates.ForAll(static count => count >= 1), StorageReason.Invalid, (Search: search, Candidates: candidates)))
                .Apply((_, _) => (Mode: this, Where: Seq<Filter<T>>()))
                .As(),
            Hybrid { Query: var query, Embedding: var embedding, VectorWeight: var weight } hybrid => (
                    query.Lowered<T>(),
                    Embedded(embedding),
                    Fault.Unless(weight is >= 0d and <= 1d, StorageReason.Invalid, (Member: nameof(Hybrid.VectorWeight), Value: weight)),
                    Fault.Unless(
                        Enum.IsDefined(hybrid.Fusion)
                            && Enum.IsDefined(hybrid.Normalization)
                            && Enum.IsDefined(hybrid.Search)
                            && hybrid.Candidates.ForAll(static count => count >= 1)
                            && (hybrid.Fusion is HybridFusion.WeightedLinear || hybrid.RankConstant >= 0),
                        StorageReason.Invalid,
                        hybrid))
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
        Fin<Unit> ready = limit < 1
            ? Fault.Of(StorageReason.Invalid, (Mode: mode.GetType(), Limit: limit))
            : mode is SearchMode.Hybrid invalid && (!Enum.IsDefined(invalid.Fusion) || !Enum.IsDefined(invalid.Normalization)
                || invalid.VectorWeight is not (>= 0d and <= 1d)
                || (invalid.Fusion is HybridFusion.ReciprocalRank && invalid.RankConstant < 0))
                ? Fault.Of(StorageReason.Invalid, invalid)
                : ValidateFusion(mode, vectorMetric);
        return ready.Map(_ => {
            IComparer<TId>? resolvedTie = tieBreaker
                ?? (typeof(IComparable<TId>).IsAssignableFrom(typeof(TId)) || typeof(IComparable).IsAssignableFrom(typeof(TId))
                    ? Comparer<TId>.Default
                    : null);
            Seq<(TId Row, double Score)> combined = mode switch {
                SearchMode.Lexical => lexical,
                SearchMode.Vector => nearest,
                SearchMode.Hybrid hybrid => hybrid.Fusion switch {
                    HybridFusion.ReciprocalRank => Aggregate(
                        lexical.Map((hit, offset) => (hit.Row, Score: (1d - hybrid.VectorWeight) / (hybrid.RankConstant + 1d + offset)))
                            + nearest.Map((hit, offset) => (hit.Row, Score: hybrid.VectorWeight / (hybrid.RankConstant + 1d + offset)))),
                    HybridFusion.WeightedLinear => hybrid.Normalization switch {
                        HybridNormalization.MaxScore => Aggregate(
                            (lexical.Fold(0d, static (most, hit) => double.Max(most, hit.Score)) is > 0d and var peak
                                ? lexical.Map(hit => (hit.Row, Score: (1d - hybrid.VectorWeight) * hit.Score / peak))
                                : lexical.Map(static hit => (hit.Row, Score: 0d)))
                            + nearest.Map(hit => (hit.Row, Score: hybrid.VectorWeight * hit.Score))),
                        HybridNormalization.MinMax => Aggregate(
                            MinMaxNormalized(lexical, floorZero: true).Map(hit => (hit.Row, Score: (1d - hybrid.VectorWeight) * hit.Score))
                            + MinMaxNormalized(nearest, floorZero: false).Map(hit => (hit.Row, Score: hybrid.VectorWeight * hit.Score))),
                    },
                },
            };
            IOrderedEnumerable<(TId Row, double Score)> ordered = combined.AsEnumerable().OrderByDescending(static hit => hit.Score);
            IEnumerable<(TId Row, double Score)> tied = resolvedTie is not null ? ordered.ThenBy(static hit => hit.Row, resolvedTie) : ordered;
            return toSeq(tied.Take(limit)).Strict();
        });

        static Seq<(TId Row, double Score)> Aggregate(Seq<(TId Row, double Score)> scored)
            => toSeq(scored.AggregateBy(static hit => hit.Row, 0d, static (sum, hit) => sum + hit.Score))
                .Map(static total => (Row: total.Key, Score: total.Value))
                .Strict();

        static Seq<(TId Row, double Score)> MinMaxNormalized(Seq<(TId Row, double Score)> items, bool floorZero) {
            if (items.IsEmpty)
                return [];
            double min = items.Fold(double.PositiveInfinity, static (low, hit) => double.Min(low, hit.Score));
            double max = items.Fold(double.NegativeInfinity, static (high, hit) => double.Max(high, hit.Score));
            double span = max - min;
            return span > 0d
                ? items.Map(hit => (hit.Row, Score: (hit.Score - min) / span)).Strict()
                : items.Map(hit => (hit.Row, Score: floorZero && hit.Score <= 0d ? 0d : 1d)).Strict();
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
