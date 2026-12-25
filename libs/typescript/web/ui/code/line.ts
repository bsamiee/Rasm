import { Array, Order, Result, Schema } from 'effect';
import type { Html } from 'effect/ui/html';

// --- [VALUES] --------------------------------------------------------------------------

const emptyLine: Line = [];

const noMarks: readonly (typeof Mark.Type)[] = [];

// --- [TYPES] ---------------------------------------------------------------------------

const Role = Schema.Literals(['comment', 'keyword', 'operator', 'punctuation', 'bracket', 'string', 'escape', 'regexp', 'number', 'constant', 'type', 'function', 'macro', 'variable', 'property', 'attribute', 'tag', 'heading', 'emphasis', 'strong', 'link', 'inserted', 'deleted', 'changed']);

const TokenStyle = Schema.Struct({ color: Schema.optionalKey(Schema.String), background: Schema.optionalKey(Schema.String), decorations: Schema.optionalKey(Schema.String), href: Schema.optionalKey(Schema.String) });

const Token = Schema.Tuple([Schema.String, Schema.optionalKey(Schema.Union([Role, TokenStyle]))]);

type Line = readonly (typeof Token.Type)[];

const Kind = Schema.Literals(['highlighted', 'focused', 'match', 'activeMatch', 'inserted', 'deleted', 'changed', 'error', 'warning', 'info']);

const Mark = Schema.Struct({ start: Schema.Natural, end: Schema.Natural, kind: Kind });

type Marks = readonly (typeof Mark.Type)[];

// --- [OPERATIONS] ----------------------------------------------------------------------

const measureLength = (line: Line): number => line.reduce((length, [text]) => length + text.length, 0);

const fromLines = (code: string, { from, to = from, kind }: { readonly from: number; readonly to?: number | undefined; readonly kind: typeof Kind.Type }): Marks => {
    const breaks = [-1, ...code.matchAll(/\n/gv).map(({ index }) => index), code.length];
    const before = breaks[from - 1];
    const end = breaks[Math.min(to, breaks.length - 1)];
    return before === undefined || end === undefined || end <= before ? noMarks : [{ start: before + 1, end, kind }];
};

const fromText = (code: string, text: string | RegExp, kind: typeof Kind.Type = 'match'): Marks =>
    code
        .matchAll(typeof text === 'string' ? new RegExp(RegExp.escape(text), 'gv') : text)
        .filter(({ 0: marksByLine }) => marksByLine !== '')
        .map(({ index, 0: marksByLine }) => ({ start: index, end: index + marksByLine.length, kind }))
        .toArray();

const lowerBound = (count: number, valueAt: (index: number) => number | undefined, offset: number, from = 0): number => {
    const middle = Math.floor((from + count) / 2);
    const isBefore = (valueAt(middle) ?? offset) < offset;
    return from >= count ? from : lowerBound(isBefore ? count : middle, valueAt, offset, isBefore ? middle + 1 : from);
};

const clip = (marks: Marks, start: number, end: number): Marks =>
    marks.flatMap((mark) => {
        const [from, to] = mark.start < mark.end || start === end ? [mark.start, mark.end] : [Math.min(mark.start, end - 1), Math.min(mark.start, end - 1) + 1];
        return (from < end && to > start) || (start === end && from <= start && to >= end) ? [{ start: Math.max(from, start) - start, end: Math.min(to, end) - start, kind: mark.kind }] : [];
    });

const segment = (line: Line, marks: Marks) => {
    const length = measureLength(line);
    const [whole, partial] = Array.partition(marks, (mark) => (mark.start <= 0 && mark.end >= length ? Result.succeed(mark.kind) : Result.fail(mark)));
    const marksByStart = Map.groupBy(partial, ({ start }) => start);
    const markEnds = new Set(partial.map(({ end }) => end));
    const edges = Array.sort(new Set([...marksByStart.keys(), ...markEnds]), Order.Number);
    const [, segments] = Array.mapAccum(line, { start: 0, edge: 0, active: noMarks }, (state, [text, style]) => {
        const end = state.start + text.length;
        const next = lowerBound(edges.length, (index) => edges[index], end, state.edge);
        const cuts = [state.start, ...edges.slice(state.edge, next).filter((edge) => edge > state.start)];
        const [last, parts] = Array.mapAccum(cuts, state.active, (current, from, index) => {
            const active = marksByStart.has(from) || markEnds.has(from) ? [...current.filter((mark) => mark.end > from), ...(marksByStart.get(from) ?? [])] : current;
            return [active, { text: text.slice(from - state.start, (cuts[index + 1] ?? end) - state.start), style, markKinds: active.map(({ kind }) => kind) }];
        });
        return [{ start: end, edge: next, active: last }, parts];
    });
    return { markKinds: whole, segments: segments.flat() };
};

const renderSegment = <Msg>(h: Html.H<Msg>, { text, style, markKinds }: ReturnType<typeof segment>['segments'][number]) => {
    const { color, background, decorations, href } = typeof style === 'object' ? style : {};
    const attributes = {
        'data-syntax': typeof style === 'string' ? style : undefined,
        'data-mark': markKinds.length === 0 ? undefined : markKinds.join(' '),
        'data-decoration': decorations,
        style: color === undefined && background === undefined ? undefined : `${color === undefined ? '' : `color:${color};`}${background === undefined ? '' : `background:${background}`}`,
    };
    const anchors = Array.fromNullishOr(href).map((url) => h.a.attrs({ ...attributes, href: url, rel: 'noreferrer', target: '_blank' }).children(text));
    return style === undefined && markKinds.length === 0 ? text : (anchors[0] ?? h.span.attrs(attributes).children(text));
};

const CodeLine = Object.assign(Schema.Array(Token), {
    Role,
    TokenStyle,
    Token,
    Mark: Object.assign(Mark, { Kind, fromLines, fromText, clip }),
    splitLines: (code: string): readonly string[] => code.split(/\r?\n/v),
    fromText: (text: string): Line => (text === '' ? emptyLine : [[text]]),
    groupMarks: (code: string, marks: Marks): readonly Marks[] => {
        const breaks = code
            .matchAll(/\r?\n/gv)
            .map(({ 0: { length }, index }) => ({ end: index, next: index + length }))
            .toArray();
        const spans = Array.zip([0, ...breaks.map(({ next }) => next)], [...breaks.map(({ end }) => end), code.length]).map(([start, end]) => ({ start, end }));
        const lineAt = (offset: number) => Math.max(0, lowerBound(spans.length, (index) => spans[index]?.start, offset + 1) - 1);
        const marksByLine = Map.groupBy(
            marks.flatMap((mark) => Array.range(lineAt(mark.start), lineAt(mark.end)).map((line) => ({ line, mark }))),
            ({ line }) => line,
        );
        return spans.map(({ start, end }, line) =>
            Array.match(marksByLine.get(line) ?? [], {
                onEmpty: () => noMarks,
                onNonEmpty: (entries) =>
                    clip(
                        entries.map(({ mark }) => mark),
                        start,
                        end,
                    ),
            }),
        );
    },
    segment,
    render: <Msg>(h: Html.H<Msg>, line: Line, marks: Marks) => {
        const { markKinds, segments } = segment(line, marks);
        return { mark: markKinds.length === 0 ? undefined : markKinds.join(' '), segments: segments.map((part) => renderSegment(h, part)) };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CodeLine };
