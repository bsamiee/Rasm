using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Text;
using static LanguageExt.Parsec.Char;

namespace Rasm.Storage.Records;

// --- [TYPES] ---------------------------------------------------------------------------

public enum HybridFusion {
    [Description("Adds the reciprocal of the place on each side, counted from RankConstant")] ReciprocalRank,
    [Description("Adds the similarity to the score by words over the best of them")] MaxScore,
    [Description("Adds both scores, each over its range")] MinMax,
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record SearchTerm(System.Range Span) {
    public sealed record Words(string Text, bool IsPhrase, System.Range Span) : SearchTerm(Span);

    public sealed record Field(string Name, string Value, System.Range Span, CompareOp Op = CompareOp.Eq) : SearchTerm(Span);

    public bool IsExcluded { get; init; }

    internal bool IsBlank => this is Words { Text: var text } && string.IsNullOrWhiteSpace(text);

    internal Fin<Either<Filter<T>, SearchTerm>> Lowered<T>() where T : class
        => this switch {
            Words => Right<Filter<T>, SearchTerm>(this),
            Field { Name: var name, Value: var value, Op: var op } =>
                from column in ColumnRef<T>.SearchNamed(name)
                from parsed in column.ParseValue(value)
                from supported in Fault.Unless(
                    column.Supports(op),
                    StorageReason.Invalid,
                    (Row: typeof(T), Column: column.MemberName, Op: op, Value: value))
                let compared = new Filter<T>.Compare(column, op, parsed)
                select Left<Filter<T>, SearchTerm>(IsExcluded ? !compared : compared),
        };
}

public sealed record SearchGrammar(Seq<string> Scopes = default, HashMap<string, string> FieldAliases = default,
    [property: Description("Words that alone state a column of truth values")] Seq<string> Flags = default) {
    internal Either<string, SearchTerm> Classified(string input, SearchTerm term)
        => term switch {
            SearchTerm.Words { IsPhrase: false, Text: var text, Span: var span, IsExcluded: var excluded } => (
                    Scopes.Find(scope => !excluded && StringComparer.OrdinalIgnoreCase.Equals(scope, text)).Map(Left<string, SearchTerm>)
                    || Flags.Find(flag => StringComparer.OrdinalIgnoreCase.Equals(flag, text))
                        .Map(flag => Right<string, SearchTerm>(new SearchTerm.Field(flag, bool.TrueString, span) { IsExcluded = excluded })))
                .IfNone(term),
            SearchTerm.Field { Name: var name, Span: var span, IsExcluded: var excluded } field => FieldAliases.AsIterable()
                .Find(alias => StringComparer.OrdinalIgnoreCase.Equals(alias.Key, name))
                .Map(SearchTerm (alias) => field with { Name = alias.Value })
                .IfNone(() => name is [var first, ..] && (char.IsLetter(first) || first is '_')
                        && name.All(static ch => char.IsLetterOrDigit(ch) || ch is '_')
                        && !(field.Op is CompareOp.Eq && field.Value.StartsWith("//", StringComparison.Ordinal))
                    ? field
                    : new SearchTerm.Words(excluded ? input[span][1..] : input[span], IsPhrase: false, span) { IsExcluded = excluded }),
            SearchTerm.Words => term,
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
        Spanned(s_quoted, static (text, span) => new SearchTerm.Words(text, IsPhrase: true, span)),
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
        Spanned(s_run, static (text, span) => new SearchTerm.Words(text, IsPhrase: false, span)));
    private static readonly Parser<Seq<SearchTerm>> s_terms =
        from lead in spaces
        from terms in Prim.many(
            from term in Prim.either(
                Spanned(
                    from dash in ch('-')
                    from single in Prim.notFollowedBy(ch('-'))
                    from inner in s_term
                    select inner,
                    static (inner, span) => inner with { Span = span, IsExcluded = true }),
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

    internal Seq<(string Text, bool IsPhrase, bool IsExcluded)> Lexemes
        => Terms.Choose(static term => term is SearchTerm.Words { Text: var text, IsPhrase: var phrase }
                ? Some((Text: SearchIndex.Folded(text).Replace(SearchIndex.Mark, "", StringComparison.Ordinal), IsPhrase: phrase, term.IsExcluded))
                : None)
            .Filter(static lexeme => !string.IsNullOrWhiteSpace(lexeme.Text));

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
            (string Text, int Start, int End)[] tokens = [.. Tokens(SearchIndex.Folded(text))];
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
           let valid = parts.Rights.IsEmpty ? !parts.Lefts.IsEmpty : parts.Rights.Exists(static term => !term.IsExcluded)
           from _ in guard<Error>(valid, () => Fault.Of(StorageReason.Invalid, (Row: typeof(T), Query: Input)))
           select (Text: this with { Terms = parts.Rights }, Where: parts.Lefts);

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

[Description("Rows by words, by nearness to a vector, or by both together")]
public sealed record SearchRequest(Option<SearchQuery> Words = default, Option<ReadOnlyMemory<float>> Nearest = default) {
    [Description("Compares the vector of every row, where an index answers approximately")]
    public bool Exact { get; init; }

    [Description("Rows each side ranks. Left out, as many as are asked for, and four times as many for words and vectors together")]
    public Option<int> Candidates { get; init; }

    [Description("Share of the vector in a score of both, from 0 to 1")]
    public double VectorWeight { get; init; } = 0.5d;

    public HybridFusion Fusion { get; init; }

    public int RankConstant { get; init; } = 60;

    internal bool IsHybrid => Words.IsSome && Nearest.IsSome;

    internal int Depth(int limit) => int.Max(limit, Candidates.IfNone(IsHybrid ? int.CreateSaturating(limit * 4L) : limit));

    internal Fin<Unit> Fused(Option<VectorMetric> metric)
        => Fault.Unless(Enum.IsDefined(Fusion) && VectorWeight is >= 0d and <= 1d && RankConstant >= 0, StorageReason.Invalid, (Fusion, VectorWeight, RankConstant))
            .Bind(_ => Fault.Unless(!IsHybrid || Fusion is not HybridFusion.MaxScore || !metric.Exists(static measured => measured is VectorMetric.InnerProduct),
                StorageReason.Unsupported, (Fusion, Metric: metric)));

    internal Fin<(SearchRequest Request, Seq<Filter<T>> Where)> Lowered<T>() where T : class
        => (
                Words.Traverse(static query => query.Lowered<T>()).As(),
                Fused(None),
                Fault.Unless(
                    (Words.IsSome || Nearest.IsSome)
                        && Candidates.ForAll(static count => count >= 1)
                        && Nearest.ForAll(static embedding => !embedding.IsEmpty && !embedding.Span.ContainsAnyExceptInRange(float.MinValue, float.MaxValue)),
                    StorageReason.Invalid,
                    (Row: typeof(T), Words: Words.IsSome, Dimensions: Nearest.Map(static embedding => embedding.Length), Candidates)))
            .Apply((lowered, _, _) => (Request: this with { Words = lowered.Map(static held => held.Text) }, Where: lowered.ToSeq().Bind(static held => held.Where)))
            .As();
}

public sealed record Hit<T>(T Value, double Score, Seq<(string Field, Seq<System.Range> Spans)> Highlights) where T : class;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SearchIndex {
    internal const string Mark = "\u064B";

    [Description("Letters, digits and marks that keyboards for the Arabic script write in several ways, folded as Lucene does for Persian. "
        + "Each character of From becomes the one at its place in To, and those beyond its end are left out")]
    public static (string From, string To) Folding { get; } = (
        "\u0622\u0623\u0625\u0671\u0624\u0626\u0649\u064A\u06D2\u0643\u0629\u06C0\u06C1\u06D5\u200C"
            + "\u0660\u0661\u0662\u0663\u0664\u0665\u0666\u0667\u0668\u0669\u06F0\u06F1\u06F2\u06F3\u06F4\u06F5\u06F6\u06F7\u06F8\u06F9"
            + "\u0640\u064B\u064C\u064D\u064E\u064F\u0650\u0651\u0652\u0653\u0654\u0655\u0670",
        "\u0627\u0627\u0627\u0627\u0648\u06CC\u06CC\u06CC\u06CC\u06A9\u0647\u0647\u0647\u0647 01234567890123456789");

    internal static string Folded(string text)
        => string.Concat(text.Select(static letter => Folding.From.IndexOf(letter, StringComparison.Ordinal) switch {
            < 0 => letter,
            var at when at < Folding.To.Length => Folding.To[at],
            _ => Mark[0],
        }));

    public static Operation<Seq<Hit<T>>> Query<T>(SearchRequest request, int limit, Option<Filter<T>> filter = default) where T : class
        => (Fault.Unless(limit >= 1, StorageReason.Invalid, (Row: typeof(T), Limit: limit)), request.Lowered<T>())
            .Apply((_, lowered) => (lowered.Request, Where: lowered.Where.Fold(filter, static (held, term) => Some(held.Map(prior => prior & term).IfNone(term)))))
            .As()
            .Reading((target, query) => target.QueryIndex(query.Request, query.Where, limit));

    public static Fin<Seq<(TId Row, double Score)>> Fuse<TId>(SearchRequest request, Seq<(TId Row, double Score)> lexical, Seq<(TId Row, double Score)> nearest, int limit,
        Option<VectorMetric> vectorMetric = default, IComparer<TId>? tieBreaker = null) where TId : notnull {
        return (Fault.Unless(limit >= 1, StorageReason.Invalid, (Row: typeof(TId), Limit: limit)), request.Fused(vectorMetric)).Apply((_, _) => Ranked()).As();

        Seq<(TId Row, double Score)> Ranked() {
            IComparer<TId>? resolved = tieBreaker
                ?? (typeof(IComparable<TId>).IsAssignableFrom(typeof(TId)) || typeof(IComparable).IsAssignableFrom(typeof(TId)) ? Comparer<TId>.Default : null);
            Seq<(TId Row, double Score)> combined = request.IsHybrid
                ? toSeq((Weighted(lexical, 1d - request.VectorWeight, byWords: true) + Weighted(nearest, request.VectorWeight, byWords: false))
                    .AggregateBy(static hit => hit.Row, 0d, static (sum, hit) => sum + hit.Score))
                    .Map(static total => (Row: total.Key, Score: total.Value))
                : lexical + nearest;
            IOrderedEnumerable<(TId Row, double Score)> scores = combined.AsEnumerable().OrderByDescending(static hit => hit.Score);
            return toSeq((resolved is null ? scores : scores.ThenBy(static hit => hit.Row, resolved)).Take(limit)).Strict();
        }

        Seq<(TId Row, double Score)> Weighted(Seq<(TId Row, double Score)> hits, double weight, bool byWords) {
            double peak = hits.Fold(byWords && request.Fusion is HybridFusion.MaxScore ? 0d : double.NegativeInfinity, static (most, hit) => double.Max(most, hit.Score));
            double least = hits.Fold(double.PositiveInfinity, static (low, hit) => double.Min(low, hit.Score));
            return (request.Fusion, byWords) switch {
                (HybridFusion.ReciprocalRank, _) => hits.Map((hit, index) => (hit.Row, weight / (request.RankConstant + 1d + index))),
                (HybridFusion.MaxScore, true) => hits.Map(hit => (hit.Row, peak > 0d ? weight * hit.Score / peak : 0d)),
                (HybridFusion.MaxScore, false) => hits.Map(hit => (hit.Row, weight * hit.Score)),
                (HybridFusion.MinMax, _) => hits.Map(hit => (hit.Row, weight * (peak > least ? (hit.Score - least) / (peak - least) : byWords && hit.Score <= 0d ? 0d : 1d))),
            };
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
