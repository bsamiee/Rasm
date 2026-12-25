import type { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { RovingFocus } from '@rasm/web-interaction/focus/roving';
import { Array, Function, HashSet, Iterable, Option, Predicate, Record, Schema, TextDiff, UndefinedOr } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Command, Mount, UiSchema, type View } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { CodeBlock } from '#/code/block';
import { CodeLine } from '#/code/line';
import { LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const HUNK = /^@@ -(?<before>\d+)(?:,(?<beforeLines>\d+))? \+(?<after>\d+)(?:,(?<afterLines>\d+))? @@/v;

const GIT = /^diff --git (?<before>"?(?:\w\/)?(?<path>.+?)"?) (?<after>"?(?:\w\/)?\k<path>"?)$/v;

const PREFIXES = new Set(['a/ b/', 'c/ i/', 'i/ w/', 'c/ w/', 'o/ w/', '1/ 2/', 'i/ c/', 'w/ i/', 'w/ c/', 'w/ o/']);

const BINARY = /^Binary files (?<before>.+) and (?<after>.+) differ$/v;

const ESCAPED = /\\(?<octal>[0-7]{3})|\\(?<letter>.)|[^\\]+/gv;

const PIECES = /[\p{L}\p{N}_]+|\s+|[^\s\p{L}\p{N}_]/gv;

const escapeBytes: Readonly<Record<string, number>> = { a: 7, b: 8, t: 9, n: 10, v: 11, f: 12, r: 13 };

const rowKinds = { Equal: { before: 1, after: 1, element: 'div', change: undefined, label: undefined }, Delete: { before: 1, after: 0, element: 'del', change: 'delete', label: 'deleted' }, Insert: { before: 0, after: 1, element: 'ins', change: 'insert', label: 'inserted' } } as const;

const tagsBySign: Readonly<Record<string, Tag>> = { '-': 'Delete', '+': 'Insert' };

const statusHeaders = [
    ['new file mode ', 'added'],
    ['--- /dev/null', 'added'],
    ['deleted file mode ', 'deleted'],
    ['+++ /dev/null', 'deleted'],
    ['rename from ', 'renamed'],
    ['copy from ', 'copied'],
] as const;

const messages = translate(
    'en',
    {
        inserted: 'Added',
        deleted: 'Deleted',
        Equal: (line: number, format: Format) => `Line ${format.number(line)}`,
        Delete: (line: number, format: Format) => `Deleted line ${format.number(line)}`,
        Insert: (line: number, format: Format) => `Added line ${format.number(line)}`,
        unchanged: (count: number, format: Format) => format.count(count, { one: 'unchanged line', other: 'unchanged lines' }),
    },
    {
        ar: {
            inserted: 'مضاف',
            deleted: 'محذوف',
            Equal: (line, format) => `السطر ${format.number(line)}`,
            Delete: (line, format) => `السطر المحذوف ${format.number(line)}`,
            Insert: (line, format) => `السطر المضاف ${format.number(line)}`,
            unchanged: (count, format) => format.plural(count, { zero: 'لا أسطر دون تغيير', one: 'سطر واحد دون تغيير', two: 'سطران دون تغيير', few: `${format.number(count)} أسطر دون تغيير`, many: `${format.number(count)} سطرًا دون تغيير`, other: `${format.number(count)} سطر دون تغيير` }),
        },
        fa: { inserted: 'افزوده', deleted: 'حذف‌شده', Equal: (line, format) => `خط ${format.number(line)}`, Delete: (line, format) => `خط حذف‌شده ${format.number(line)}`, Insert: (line, format) => `خط افزوده ${format.number(line)}`, unchanged: (count, format) => format.count(count, { other: 'خط بدون تغییر' }) },
    },
);

// --- [TYPES] ---------------------------------------------------------------------------

const Tag = Schema.Literals(['Equal', 'Delete', 'Insert']);

const Row = Schema.Struct({ _tag: Tag, text: Schema.String, before: Schema.Natural, after: Schema.Natural });

const Hunk = Schema.Struct({ before: Schema.Natural, after: Schema.Natural, rows: Schema.Array(Row) });

const PatchFile = Schema.Struct({
    before: Schema.optionalKey(Schema.String),
    after: Schema.optionalKey(Schema.String),
    mode: Schema.optionalKey(Schema.Struct({ before: Schema.String, after: Schema.String })),
    status: Schema.Literals(['added', 'deleted', 'renamed', 'copied', 'changed']),
    isBinary: Schema.Boolean,
    additions: Schema.Natural,
    deletions: Schema.Natural,
    hunks: Schema.Array(Hunk),
});

const Address = Schema.Struct({ side: Schema.Literals(['before', 'after']), line: Schema.Natural });

const Source = Schema.Union([Schema.Struct({ file: PatchFile }), Schema.Struct({ before: Schema.String, after: Schema.String, context: Schema.optionalKey(Schema.Natural) })]);

const Props = Schema.Struct({ source: Source, language: Schema.String, label: Schema.String, layout: Schema.optionalKey(Schema.Literals(['unified', 'split'])), lineWrapping: Schema.optionalKey(Schema.Boolean), hasLineButtons: Schema.Boolean });

const Message = UiSchema.TaggedEnum({ GapExpanded: { from: Schema.Natural }, LinePressed: { address: Address }, FocusMoved: {} });

const Events = UiSchema.TaggedEnum({ LinePressed: { address: Address } });

type Tag = typeof Tag.Type;

type Row = typeof Row.Type;

type Hunk = typeof Hunk.Type;

type Count = { readonly before: number; readonly after: number };

type Line = typeof CodeLine.Type;

type Marks = readonly (typeof CodeLine.Mark.Type)[];

type MarksByRow = ReadonlyMap<Row, Marks>;

type ClassifiedLine = { readonly line: string; readonly hunk?: Hunk; readonly row?: Tag; readonly startsFile?: boolean };

type ClassifierState = { readonly remaining: Count; readonly isHeader: boolean };

// --- [PATCH] ---------------------------------------------------------------------------

const numberRows = (start: Count, lines: readonly { readonly _tag: Tag; readonly text: string }[]): Hunk => ({
    ...start,
    rows: Array.mapAccum(lines, start, (position, { _tag, text }) => [
        { before: position.before + rowKinds[_tag].before, after: position.after + rowKinds[_tag].after },
        { _tag, text, before: position.before, after: position.after },
    ])[1],
});

const classifyHunkLine = ({ remaining, isHeader }: ClassifierState, line: string): readonly [ClassifierState, ClassifiedLine] => {
    const row = tagsBySign[line.charAt(0)] ?? 'Equal';
    return line.startsWith('\\')
        ? [{ remaining, isHeader }, { line }]
        : [
              { remaining: { before: remaining.before - rowKinds[row].before, after: remaining.after - rowKinds[row].after }, isHeader },
              { line, row },
          ];
};

const classifyHeaderLine = ({ remaining, isHeader }: ClassifierState, line: string, next = ''): readonly [ClassifierState, ClassifiedLine] => {
    const isGit = line.startsWith('diff --git ');
    const isPair = line.startsWith('--- ') && next.startsWith('+++ ');
    const isBinary = BINARY.test(line);
    return [
        { remaining, isHeader: isGit || isPair || (isHeader && !isBinary) },
        { line, startsFile: isGit || ((isPair || isBinary) && !isHeader) },
    ];
};

const startHunk = (line: string): Option.Option<readonly [ClassifierState, ClassifiedLine]> =>
    Option.map(Option.fromNullishOr(HUNK.exec(line)?.groups), ({ before, beforeLines = '1', after, afterLines = '1' }) => {
        const remaining = { before: Number(beforeLines), after: Number(afterLines) };
        const hunk = { before: Number(before) + (remaining.before === 0 ? 1 : 0), after: Number(after) + (remaining.after === 0 ? 1 : 0), rows: [] };
        return [
            { remaining, isHeader: false },
            { line, hunk },
        ];
    });

const classifyLines = (lines: readonly string[]): readonly ClassifiedLine[] =>
    Array.mapAccum(lines, { remaining: { before: 0, after: 0 }, isHeader: false }, (state: ClassifierState, line, index) => (state.remaining.before > 0 || state.remaining.after > 0 ? classifyHunkLine(state, line) : Option.getOrElse(startHunk(line), () => classifyHeaderLine(state, line, lines[index + 1]))))[1];

const splitBefore = <A>(items: readonly A[], startsGroup: (item: A) => boolean): readonly Array.NonEmptyReadonlyArray<A>[] => {
    const starts = items.flatMap((item, index) => (startsGroup(item) ? [index] : []));
    return Array.zip(starts, [...starts.slice(1), items.length]).flatMap(([from, to]) => Array.liftPredicate<readonly A[], Array.NonEmptyReadonlyArray<A>>(Array.isReadonlyArrayNonEmpty)(items.slice(from, to)));
};

const unquotePath = (quotedPath: string): string => {
    const [path = ''] = quotedPath.split('\t', 1);
    const bytes = path
        .slice(1, -1)
        .matchAll(ESCAPED)
        .flatMap(({ 0: text, groups = {} }): Iterable<number> => {
            const { octal, letter } = groups;
            const escapedByte = UndefinedOr.map(letter, (escape) => escapeBytes[escape] ?? escape.charCodeAt(0));
            const byte = octal === undefined ? escapedByte : Number.parseInt(octal, 8);
            return byte === undefined ? new TextEncoder().encode(text) : [byte];
        });
    return path.startsWith('"') ? new TextDecoder().decode(Uint8Array.from(bytes)) : path;
};

const createFile = (lines: Array.NonEmptyReadonlyArray<ClassifiedLine>): typeof PatchFile.Type => {
    const head = Array.takeWhile(lines, ({ hunk }) => hunk === undefined).map(({ line }) => line);
    const findHeader = (name: string) => head.find((line) => line.startsWith(name))?.slice(name.length);
    const git = GIT.exec(head[0] ?? '')?.groups;
    const binary = head.map((line) => BINARY.exec(line)?.groups).find(Predicate.isNotUndefined);
    const statedPaths = { before: findHeader('--- ') ?? binary?.['before'] ?? git?.['before'], after: findHeader('+++ ') ?? binary?.['after'] ?? git?.['after'] };
    const prefixes = [git?.['before'] ?? statedPaths.before ?? '', git?.['after'] ?? statedPaths.after ?? ''].map((path) => unquotePath(path).slice(0, 2)).join(' ');
    const parsePath = (movedPath: string | undefined, statedPath: string | undefined) => UndefinedOr.map(movedPath, unquotePath) ?? UndefinedOr.map(statedPath, (path) => unquotePath(path).slice(PREFIXES.has(prefixes) ? 2 : 0));
    const before = parsePath(findHeader('rename from ') ?? findHeader('copy from '), statedPaths.before);
    const after = parsePath(findHeader('rename to ') ?? findHeader('copy to '), statedPaths.after);
    const mode = Option.all({ before: Option.fromUndefinedOr(findHeader('old mode ')), after: Option.fromUndefinedOr(findHeader('new mode ')) });
    const status = statusHeaders.find(([name]) => findHeader(name) !== undefined)?.[1] ?? 'changed';
    const hunks = splitBefore(lines, ({ hunk }) => hunk !== undefined).flatMap(([{ hunk = { before: 1, after: 1, rows: [] } }, ...rows]) => {
        const { before: first, after: second } = hunk;
        return numberRows(
            { before: first, after: second },
            rows.flatMap(({ row, line }) => Array.fromNullishOr(row).map((_tag) => ({ _tag, text: line.slice(1) }))),
        );
    });
    const rows = hunks.flatMap((hunk) => hunk.rows);
    return {
        ...(before !== undefined && status !== 'added' && { before }),
        ...(after !== undefined && status !== 'deleted' && { after }),
        ...Record.getSomes({ mode }),
        status,
        isBinary: binary !== undefined || findHeader('GIT binary patch') !== undefined,
        additions: rows.filter(({ _tag }) => _tag === 'Insert').length,
        deletions: rows.filter(({ _tag }) => _tag === 'Delete').length,
        hunks,
    };
};

const parsePatch = (patch: string): readonly (typeof PatchFile.Type)[] => {
    const lines = classifyLines(CodeLine.splitLines(patch.replace(/\r?\n$/v, '')));
    const first = lines.findIndex(({ hunk }) => hunk !== undefined);
    const files = splitBefore(lines, ({ startsFile = false }) => startsFile);
    const headerlessFiles = splitBefore(lines.slice(Math.max(0, first)), (line) => line === lines[first]);
    return (files.length === 0 ? headerlessFiles : files).map(createFile);
};

// --- [TEXTS] ---------------------------------------------------------------------------

const createHunks = (before: string, after: string, { context, maxEdits }: { readonly context?: number | undefined; readonly maxEdits?: number | undefined } = {}): readonly Hunk[] =>
    TextDiff.hunks(TextDiff.lines(before, after, { maxEdits }), { context }).map(({ beforeStart, afterStart, lines }) =>
        numberRows(
            { before: beforeStart + 1, after: afterStart + 1 },
            lines.map(({ _tag, text }) => ({ _tag, text: text.replace(/\r?\n$/v, '') })),
        ),
    );

const diffWords = (before: string, after: string) => {
    const wordsBefore = before.match(PIECES) ?? [];
    const wordsAfter = after.match(PIECES) ?? [];
    const edits = TextDiff.diff(wordsBefore, wordsAfter);
    const countNonSpace = (pieces: readonly string[]) => pieces.join('').replaceAll(/\s/gv, '').length;
    const equalLength = countNonSpace(edits.flatMap((edit) => (edit._tag === 'Equal' ? edit.items : [])));
    const isRelated = equalLength > 0 && 2 * equalLength >= Math.min(countNonSpace(wordsBefore), countNonSpace(wordsAfter));
    const ranges = (side: Tag) => {
        const sideEdits = edits.filter(({ _tag }) => _tag === 'Equal' || _tag === side);
        return Array.mapAccum(sideEdits, 0, (start, { _tag, items }) => {
            const end = start + items.join('').length;
            return [end, _tag === side && items.join('').trim() !== '' ? Option.some({ start, end }) : Option.none()];
        })[1];
    };
    return { before: isRelated ? Array.getSomes(ranges('Delete')) : [], after: isRelated ? Array.getSomes(ranges('Insert')) : [] };
};

// --- [ROWS] ----------------------------------------------------------------------------

const getAddress = ({ _tag, before, after }: Row): typeof Address.Type => (_tag === 'Delete' ? { side: 'before', line: before } : { side: 'after', line: after });

const getHunks = Function.memoize((source: typeof Source.Type): readonly Hunk[] => ('file' in source ? source.file.hunks : createHunks(source.before, source.after, { context: source.context })));

const getSideTexts = Function.memoize((source: typeof Source.Type) => {
    const joinRows = ({ rows }: Hunk, omittedTag: Tag) => rows.flatMap(({ _tag, text }) => (_tag === omittedTag ? [] : [text])).join('\n');
    return 'file' in source
        ? source.file.hunks.flatMap((hunk) => [
              { side: 'before' as const, first: hunk.before, code: joinRows(hunk, 'Insert') },
              { side: 'after' as const, first: hunk.after, code: joinRows(hunk, 'Delete') },
          ])
        : (['before', 'after'] as const).map((side) => ({ side, first: 1, code: source[side] }));
});

const pairRows = (rows: readonly Row[]): readonly (readonly [before: Row | undefined, after: Row | undefined])[] =>
    Array.fromIterable(Iterable.groupWith(rows, (row, next) => (row._tag === 'Equal') === (next._tag === 'Equal'))).flatMap((run) => {
        const before = run.filter(({ _tag }) => _tag !== 'Insert');
        const after = run.filter(({ _tag }) => _tag !== 'Delete');
        return Array.makeBy(Math.max(before.length, after.length), (index) => [before[index], after[index]] as const);
    });

const createWordMarks = (before: Row, after: Row): readonly (readonly [Row, Marks])[] => {
    const ranges = diffWords(before.text, after.text);
    return [
        [before, ranges.before.map((range) => ({ ...range, kind: 'deleted' }))],
        [after, ranges.after.map((range) => ({ ...range, kind: 'inserted' }))],
    ];
};

const getWordMarks = Function.memoize((rows: readonly Row[]): MarksByRow => new Map(pairRows(rows).flatMap(([before, after]) => (before === undefined || after === undefined || before === after ? [] : createWordMarks(before, after)))));

const createSections = (source: typeof Source.Type, expandedGaps: HashSet.HashSet<number>) => {
    const allLines = 'file' in source ? [] : CodeLine.splitLines(source.after);
    const hunks = getHunks(source);
    return [...hunks, undefined].map((hunk, index) => {
        const last = hunks[index - 1]?.rows.at(-1);
        const from = { before: last === undefined ? 1 : last.before + rowKinds[last._tag].before, after: last === undefined ? 1 : last.after + rowKinds[last._tag].after };
        const count = Math.max(0, (hunk?.after ?? ('file' in source ? from.after : allLines.length + 1)) - from.after);
        const isExpanded = HashSet.has(expandedGaps, from.after);
        const hiddenRows = isExpanded && count > 0 ? Array.makeBy(count, (offset): Row => ({ _tag: 'Equal', text: allLines[from.after - 1 + offset] ?? '', before: from.before + offset, after: from.after + offset })) : [];
        return { gap: count === 0 || isExpanded ? undefined : { from: from.after, count }, rows: [...hiddenRows, ...(hunk?.rows ?? [])], marks: getWordMarks(hunk?.rows ?? []) };
    });
};

const RootRef = Html.ref('CodeDiffRoot', 'section');

const Diff = Html.component({
    name: 'CodeDiff',
    props: Props,
    model: Schema.Struct({ expandedGaps: Schema.HashSet(Schema.Natural) }),
    message: Message,
    events: Events,
    reads: { locale: { provider: LocaleProvider, optional: true } },
    queries: { sides: { queryMany: CodeBlock.HighlightCode, args: ({ props: { source, language } }) => Array.fromIterable(new Set(getSideTexts(source).map(({ code }) => code))).map((code) => ({ language, code })), restore: false } },
}).make({
    init: () => ({ expandedGaps: HashSet.empty<number>() }),
    update: { GapExpanded: ($, { from }) => $.evolve({ expandedGaps: HashSet.add(from) }).run(Command.asNoop(HtmlCommand.Focus.make({ ref: RootRef, options: { preventScroll: true } }))), LinePressed: ($, { address }) => $.emit(Events.LinePressed({ address })), FocusMoved: ($) => $.model },
    parts: (p, { expandedGaps }) => {
        const { source, layout = 'unified', lineWrapping = layout === 'split', label, hasLineButtons } = p.props;
        const text = messages(p.reads.locale);
        const linesByCode = new Map(p.queries.sides.map(({ args, result }) => [args.code, Option.getOrElse(AsyncResult.value(result), (): readonly Line[] => [])] as const));
        const sections = createSections(source, expandedGaps);
        const digits = `${sections.reduce((most, { rows }) => rows.reduce((last, { before, after }) => Math.max(last, before, after), most), 1)}`.length;
        return {
            sections,
            layout,
            text,
            getHighlightedLine: ({ side, line }: typeof Address.Type, rowText: string): Line => {
                const sideText = getSideTexts(source).findLast((candidate) => candidate.side === side && candidate.first <= line);
                const highlightedLine = sideText === undefined ? undefined : linesByCode.get(sideText.code)?.[line - sideText.first];
                return highlightedLine?.map(([segment]) => segment).join('') === rowText ? highlightedLine : CodeLine.fromText(rowText);
            },
            root: p.part('section', (b) => {
                const section = b.ref(RootRef).attrs({ part: 'CodeDiff', role: hasLineButtons ? 'group' : 'region', tabindex: '0', translate: 'no', dir: 'ltr', 'aria-label': label, 'data-layout': layout, 'data-line-wrapping': lineWrapping ? '' : undefined, style: `--digits:${digits}` });
                return hasLineButtons ? section.onMount(RovingFocus({}).pipe(Mount.map(() => Message.FocusMoved()))) : section;
            }),
            gap: 'file' in source ? undefined : p.part('button', (b, { from }: { readonly from: number }) => b.attrs({ part: 'CodeDiff-expand', type: 'button' }).on('click', Message.GapExpanded({ from }))),
            lineButton: hasLineButtons
                ? p.part('button', (b, { address, tag }: { readonly address: typeof Address.Type; readonly tag: Tag }) => b.attrs({ part: 'CodeDiff-lineButton', type: 'button', 'aria-label': text[tag](address.line), [RovingFocus.item]: `${address.side}-${address.line}` }).on('click', Message.LinePressed({ address })))
                : undefined,
        };
    },
});

const renderDiff = <Msg>(h: Html.H<Msg>, { layout, sections, text, getHighlightedLine, root, gap, lineButton }: Parameters<NonNullable<Parameters<typeof Diff>[1]['view']>>[0], renderAnnotation: ((address: typeof Address.Type) => View.Content<Msg> | undefined) | undefined) => {
    const renderRow = (row: Row, address: typeof Address.Type, marks: MarksByRow, sides: readonly ('before' | 'after')[]) => {
        const { element, change, label } = rowKinds[row._tag];
        const numbers = sides.map((side) => h.span.attrs({ part: 'CodeDiff-number', 'data-line': change === undefined || address.side === side ? `${row[side]}` : undefined }));
        return h[element]
            .attrs({ part: 'CodeDiff-row', 'data-change': change })
            .children([
                lineButton === undefined ? h.span.attrs({ part: 'CodeDiff-numbers' }).children(numbers) : lineButton(h.button, { address, tag: row._tag }).children(numbers),
                label === undefined ? undefined : h.span.attrs({ part: 'CodeDiff-changeLabel', 'data-visually-hidden': '' }).children(text[label]),
                h.code.attrs({ part: 'CodeDiff-content' }).children(CodeLine.render(h, getHighlightedLine(address, row.text), marks.get(row) ?? []).segments),
            ]);
    };
    const renderPair = ([before, after]: readonly [Row | undefined, Row | undefined], marks: MarksByRow) => {
        const renderCell = (row: Row | undefined, side: 'before' | 'after') => (row === undefined ? h.div.attrs({ part: 'CodeDiff-row', 'data-change': 'none' }) : renderRow(row, { side, line: row[side] }, marks, [side]));
        const annotatedRows = Array.dedupeWith([before, after].filter(Predicate.isNotUndefined), (one, other) => one === other);
        return [renderCell(before, 'before'), renderCell(after, 'after'), ...annotatedRows.map((row) => renderAnnotation?.(getAddress(row)))];
    };
    return root(h.section).children(
        sections.flatMap(({ gap: hiddenRange, rows, marks }) => [
            hiddenRange === undefined ? undefined : (gap?.(h.button, hiddenRange) ?? h.div.attrs({ part: 'CodeDiff-expand' })).children(text.unchanged(hiddenRange.count)),
            ...(layout === 'split' ? pairRows(rows).flatMap((pair) => renderPair(pair, marks)) : rows.flatMap((row) => [renderRow(row, getAddress(row), marks, ['before', 'after']), renderAnnotation?.(getAddress(row))])),
        ]),
    );
};

const CodeDiff = Object.assign(
    <Msg>(
        h: Html.H<Msg>,
        options: Omit<typeof Props.Type, 'source' | 'hasLineButtons'> &
            (Extract<typeof Source.Type, { readonly file: unknown }> | Extract<typeof Source.Type, { readonly before: string }>) & { readonly key?: string; readonly onLinePress?: (address: typeof Address.Type) => Msg; readonly renderAnnotation?: (address: typeof Address.Type) => View.Content<Msg> | undefined },
    ) => {
        const { key, label, language, layout, lineWrapping, onLinePress, renderAnnotation } = options;
        const source = 'file' in options ? { file: options.file } : { before: options.before, after: options.after, ...(options.context !== undefined && { context: options.context }) };
        return Diff(h, {
            ...(key !== undefined && { key }),
            props: { source, label, language, hasLineButtons: onLinePress !== undefined, ...(layout !== undefined && { layout }), ...(lineWrapping !== undefined && { lineWrapping }) },
            onEmit: { LinePressed: ({ address }) => onLinePress?.(address) },
            view: (parts) => renderDiff(h, parts, renderAnnotation),
        });
    },
    { File: PatchFile, parsePatch },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { CodeDiff };
