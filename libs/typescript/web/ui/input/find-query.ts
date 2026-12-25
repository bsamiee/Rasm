import { Array, Data, Formatter, Iterable, Number, Option, Predicate, Result, Schema, Struct, UndefinedOr } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const wordCharacter = String.raw`[\p{L}\p{N}\p{Pc}\p{Mn}\p{Mc}]`;

const wordBoundary = String.raw`(?:(?<=${wordCharacter})(?!${wordCharacter})|(?<!${wordCharacter})(?=${wordCharacter}))`;

const symbolCharacter = /^[^\s\p{L}\p{Mc}\p{Mn}\p{N}\p{Pc}]$/v;

const templateReference = /\$(?:(?<dollar>\$)|(?<whole>&)|<(?<name>[^>]+)>|(?<index>\d{1,2}))/gv;

// --- [TYPES] ---------------------------------------------------------------------------

const Span = Schema.Struct({ start: Schema.Natural, end: Schema.Natural });

const SearchOption = Schema.Literals(['caseSensitive', 'wholeWord', 'regularExpression', 'matchDiacritics', 'wrapAround', 'inSelection']);

interface Edit {
    readonly span: typeof Span.Type;
    readonly text: string;
}

class FindResult extends Data.Class<{ readonly matches: readonly RegExpExecArray[]; readonly ranges: readonly (typeof Span.Type)[]; readonly activeIndex: number | null }> {
    get spans(): readonly (typeof Span.Type)[] {
        return this.matches.map(spanOf);
    }
}

class FindQuery extends Schema.Class<FindQuery, { readonly brand: unique symbol }>('FindQuery')({ pattern: Schema.String, replacement: Schema.String, options: Schema.Array(SearchOption), anchor: Schema.NullOr(Schema.Struct({ offset: Schema.Natural, skipsEmptyMatch: Schema.Boolean })) }) {
    static readonly Span = Span;
    static readonly Option = SearchOption;
    static readonly Result = FindResult;
    static readonly empty = new FindQuery({ pattern: '', replacement: '', options: ['wrapAround'], anchor: null });

    update(changes: Partial<Pick<FindQuery, 'pattern' | 'replacement' | 'options' | 'anchor'>>): FindQuery {
        return new FindQuery({ ...Struct.pick(this, ['pattern', 'replacement', 'options', 'anchor']), ...changes });
    }

    has(option: typeof SearchOption.Type): boolean {
        return this.options.includes(option);
    }

    search(text: string, selection: readonly (typeof Span.Type)[] = []): Result.Result<FindResult, string> {
        const ranges = this.has('inSelection') ? mergeSpans(text, selection) : [{ start: 0, end: text.length }];
        return Result.map(compilePattern(this), (pattern) => {
            const matches = pattern === undefined ? [] : ranges.flatMap((range) => matchRange(pattern, text, range));
            return new FindResult({ matches, ranges, activeIndex: findActiveIndex(this, matches) });
        });
    }

    step({ matches, activeIndex }: FindResult, offset: number): FindQuery {
        const lastIndex = matches.length - 1;
        const startIndex = offset < 0 ? lastIndex : 0;
        const nextIndex = activeIndex === null ? startIndex : activeIndex + offset;
        const index = this.has('wrapAround') ? (nextIndex + matches.length) % matches.length : Number.clamp(nextIndex, { minimum: 0, maximum: lastIndex });
        return UndefinedOr.match(matches[index], { onUndefined: () => this, onDefined: (match) => this.update({ anchor: { offset: match.index, skipsEmptyMatch: false } }) });
    }

    replace(text: string, scope: 'active' | 'all', selection?: readonly (typeof Span.Type)[]): Option.Option<{ readonly text: string; readonly count: number; readonly query: FindQuery; readonly selection: readonly (typeof Span.Type)[] }> {
        return Option.flatMap(Result.getSuccess(this.search(text, selection)), ({ matches, ranges, activeIndex }) =>
            Array.match(scope === 'all' ? matches : matches.filter((_, index) => index === activeIndex), {
                onEmpty: () => Option.none(),
                onNonEmpty: (replacedMatches) => {
                    const edits = Array.map(replacedMatches, (match): Edit => ({ span: spanOf(match), text: this.has('regularExpression') ? expandTemplate(match, this.replacement) : this.replacement }));
                    const { span } = Array.lastNonEmpty(edits);
                    const mapOffset = createOffsetMap(edits);
                    return Option.some({
                        text: applyEdits(text, edits),
                        count: edits.length,
                        query: this.update({ anchor: { offset: mapOffset(span.end, 'after'), skipsEmptyMatch: span.start === span.end } }),
                        selection: ranges.map(({ start, end }) => ({ start: mapOffset(start, 'before'), end: mapOffset(end, 'after') })),
                    });
                },
            }),
        );
    }
}

// --- [SEARCH] --------------------------------------------------------------------------

const spanOf = ({ index, 0: match }: RegExpExecArray): typeof Span.Type => ({ start: index, end: index + match.length });

const findActiveIndex = (query: FindQuery, matches: readonly RegExpExecArray[]): number | null =>
    Option.fromNullOr(query.anchor).pipe(
        Option.flatMap(({ offset, skipsEmptyMatch }) => {
            const canActivate = (match: RegExpExecArray) => !(skipsEmptyMatch && match.index === offset && match[0] === '');
            return Option.orElse(
                Array.findFirstIndex(matches, (match) => match.index >= offset && canActivate(match)),
                () => (query.has('wrapAround') ? Array.findFirstIndex(matches, canActivate) : Option.none()),
            );
        }),
        Option.getOrNull,
    );

const boundCharacter = (character: string | undefined, lookaround: '(?<!' | '(?!') => `${lookaround}${wordCharacter})${character !== undefined && symbolCharacter.test(character) ? `${lookaround}${RegExp.escape(character)})` : ''}`;

const boundPattern = (pattern: string, source: string, isExpression: boolean) => {
    const characters = Array.fromIterable(pattern);
    return isExpression ? `${wordBoundary}(?:${source})${wordBoundary}` : `${boundCharacter(characters[0], '(?<!')}(?:${source})${boundCharacter(characters.at(-1), '(?!')}`;
};

const compilePattern = (query: FindQuery): Result.Result<RegExp | undefined, string> => {
    const { pattern } = query;
    const isExpression = query.has('regularExpression');
    const source = isExpression ? pattern : RegExp.escape(pattern);
    return Result.try({ try: () => (pattern === '' ? undefined : new RegExp(query.has('wholeWord') ? boundPattern(pattern, source, isExpression) : source, query.has('caseSensitive') ? 'gmu' : 'gimu')), catch: (cause) => (Predicate.isError(cause) ? cause.message : Formatter.format(cause)) });
};

const matchRange = (pattern: RegExp, text: string, { start, end }: typeof Span.Type): readonly RegExpExecArray[] =>
    Array.fromIterable(
        Iterable.filter(
            Iterable.takeWhile(text.matchAll(Object.assign(new RegExp(pattern), { lastIndex: start })), ({ index }) => index <= end),
            (match) => spanOf(match).end <= end,
        ),
    );

const isInsideCharacter = (text: string, offset: number) => offset > 0 && offset < text.length && text.codePointAt(offset - 1) !== text.charCodeAt(offset - 1);

const mergeSpans = (text: string, spans: readonly (typeof Span.Type)[]): readonly (typeof Span.Type)[] =>
    Array.reduce(
        Array.sortWith(
            spans.filter(({ start, end }) => start < end && end <= text.length && !isInsideCharacter(text, start) && !isInsideCharacter(text, end)),
            Struct.get('start'),
            Number.Order,
        ),
        Array.empty<typeof Span.Type>(),
        (merged, span) =>
            Option.match(
                Option.filter(Array.last(merged), ({ end }) => span.start <= end),
                { onNone: () => [...merged, span], onSome: ({ start, end }) => [...merged.slice(0, -1), { start, end: Number.max(end, span.end) }] },
            ),
    );

// --- [REPLACE] -------------------------------------------------------------------------

const applyEdits = (text: string, edits: Array.NonEmptyReadonlyArray<Edit>) => {
    const starts = [0, ...edits.map(({ span }) => span.end)];
    return [...Array.zipWith(edits, starts, (edit, start) => text.slice(start, edit.span.start) + edit.text), text.slice(starts.at(-1))].join('');
};

const resolveReference = (match: RegExpExecArray, { groups: { dollar, whole, name, index } = {} }: RegExpExecArray): string => {
    const group = name === undefined ? match[globalThis.Number(index)] : match.groups?.[name];
    return dollar ?? (whole === undefined ? (group ?? '') : match[0]);
};

const expandTemplate = (match: RegExpExecArray, template: string): string =>
    Array.match(Array.fromIterable(template.matchAll(templateReference)), {
        onEmpty: () => template,
        onNonEmpty: (references) =>
            applyEdits(
                template,
                Array.map(references, (reference): Edit => ({ span: spanOf(reference), text: resolveReference(match, reference) })),
            ),
    });

const createOffsetMap =
    (edits: readonly Edit[]) =>
    (offset: number, side: 'before' | 'after'): number => {
        const precedingEdits = edits.filter(({ span }) => (side === 'before' ? span.start < offset : span.start <= offset));
        const measureGrowth = (list: readonly Edit[]) => Number.sumAll(list.map(({ span, text }) => text.length - (span.end - span.start)));
        return Option.match(Array.last(precedingEdits), { onNone: () => offset, onSome: ({ span }) => (offset < span.end ? span.start + measureGrowth(precedingEdits.slice(0, -1)) : offset + measureGrowth(precedingEdits)) });
    };

// --- [EXPORTS] -------------------------------------------------------------------------

export { FindQuery };
