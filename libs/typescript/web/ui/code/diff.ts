import type { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { RovingFocus } from '@rasm/web-interaction/focus/roving';
import { Array, Equal, Function, HashSet, Iterable, Option, Predicate, Record, Schema, Struct, TextDiff, UndefinedOr } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Command, Component, Mount, UiSchema, type View } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { CodeBlock } from '#/code/block';
import { CodeLine } from '#/code/line';
import { Localized } from '#/localized';
import { Part } from '#/part';

// --- [VALUES] --------------------------------------------------------------------------

const HUNK = /^@@ -(?<before>\d+)(?:,(?<beforeLines>\d+))? \+(?<after>\d+)(?:,(?<afterLines>\d+))? @@/v;

const GIT = /^diff --git (?<before>"?(?:\w\/)?(?<path>.+?)"?) (?<after>"?(?:\w\/)?\k<path>"?)$/v;

const PREFIXES = new Set(['a/ b/', 'c/ i/', 'i/ w/', 'c/ w/', 'o/ w/', '1/ 2/', 'i/ c/', 'w/ i/', 'w/ c/', 'w/ o/']);

const BINARY = /^Binary files (?<before>.+) and (?<after>.+) differ$/v;

const ESCAPED = /\\(?<octal>[0-7]{3})|\\(?<letter>.)|[^\\]+/gv;

const PIECES = /[\p{L}\p{N}_]+|\s+|[^\s\p{L}\p{N}_]/gv;

const escapeBytes: Readonly<Record<string, number>> = { a: 7, b: 8, t: 9, n: 10, v: 11, f: 12, r: 13 };

const rowKinds = { Equal: { before: 1, after: 1, element: 'div', change: undefined, label: undefined }, Delete: { before: 1, after: 0, element: 'del', change: 'delete', label: 'deleted' }, Insert: { before: 0, after: 1, element: 'ins', change: 'insert', label: 'inserted' } } as const;

const decisionKeys: Readonly<Record<string, boolean>> = { Enter: true, Backspace: false };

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
        change: ({ position, count }: { readonly position: number; readonly count: number }, format: Format) => `Change ${format.number(position)} of ${format.number(count)}`,
        keep: 'Keep',
        undo: 'Undo',
    },
    {
        ar: {
            inserted: 'مضاف',
            deleted: 'محذوف',
            Equal: (line, format) => `السطر ${format.number(line)}`,
            Delete: (line, format) => `السطر المحذوف ${format.number(line)}`,
            Insert: (line, format) => `السطر المضاف ${format.number(line)}`,
            unchanged: (count, format) => format.plural(count, { zero: 'لا أسطر دون تغيير', one: 'سطر واحد دون تغيير', two: 'سطران دون تغيير', few: `${format.number(count)} أسطر دون تغيير`, many: `${format.number(count)} سطرًا دون تغيير`, other: `${format.number(count)} سطر دون تغيير` }),
            change: ({ position, count }, format) => `التغيير ${format.number(position)} من ${format.number(count)}`,
            keep: 'إبقاء',
            undo: 'تراجع',
        },
        fa: {
            inserted: 'افزوده',
            deleted: 'حذف‌شده',
            Equal: (line, format) => `خط ${format.number(line)}`,
            Delete: (line, format) => `خط حذف‌شده ${format.number(line)}`,
            Insert: (line, format) => `خط افزوده ${format.number(line)}`,
            unchanged: (count, format) => format.count(count, { other: 'خط بدون تغییر' }),
            change: ({ position, count }, format) => `تغییر ${format.number(position)} از ${format.number(count)}`,
            keep: 'نگه داشتن',
            undo: 'برگرداندن',
        },
    },
);

// --- [TYPES] ---------------------------------------------------------------------------

const Tag = Schema.Literals(Struct.keys(rowKinds));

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

const Texts = Schema.Struct({ before: Schema.String, after: Schema.String });

const Decision = Schema.Struct({ ...Texts.fields, isKept: Schema.Boolean, remainingCount: Schema.Natural });

const Source = Schema.Union([Schema.Struct({ file: PatchFile }), Schema.Struct({ ...Texts.fields, context: Schema.optionalKey(Schema.Natural) })]);

const Props = Schema.Struct({ source: Source, language: Schema.String, label: Schema.String, layout: Schema.optionalKey(Schema.Literals(['unified', 'split'])), lineWrapping: Schema.optionalKey(Schema.Boolean), hasLineButtons: Schema.Boolean, hasDecisions: Schema.Boolean });

const Message = UiSchema.TaggedEnum({ GapExpanded: { from: Schema.Natural }, LinePressed: { address: Address }, FocusMoved: {}, ChangeDecided: { index: Schema.Natural, isKept: Schema.Boolean }, SourceChanged: {} });

const Events = UiSchema.TaggedEnum({ LinePressed: { address: Address }, ChangeDecided: Decision.fields });

type Tag = typeof Tag.Type;

type Row = typeof Row.Type;

type Hunk = typeof Hunk.Type;

type Count = Omit<Hunk, 'rows'>;

type Line = typeof CodeLine.Type;

type Marks = readonly (typeof CodeLine.Mark.Type)[];

type MarksByRow = ReadonlyMap<Row, Marks>;

type ClassifiedLine = { readonly line: string; readonly hunk?: Count; readonly row?: TextDiff.HunkLine; readonly startsFile?: boolean };

type ClassifierState = Count & { readonly isHeader: boolean };

// --- [PATCH] ---------------------------------------------------------------------------

const advance = ({ before, after }: Count, tag: Tag) => ({ before: before + rowKinds[tag].before, after: after + rowKinds[tag].after });

const numberRows = (start: Count, lines: readonly TextDiff.HunkLine[]): Hunk => ({ ...start, rows: Array.mapAccum(lines, start, (position, { _tag, text }) => [advance(position, _tag), { _tag, text, ...position }])[1] });

const classifyHeader = ({ isHeader }: ClassifierState, line: string, next = ''): readonly [ClassifierState, ClassifiedLine] => {
    const start = HUNK.exec(line)?.groups;
    const before = Number(start?.['beforeLines'] ?? 1);
    const after = Number(start?.['afterLines'] ?? 1);
    const isGit = line.startsWith('diff --git ');
    const isPair = line.startsWith('--- ') && next.startsWith('+++ ');
    const isBinary = BINARY.test(line);
    return start === undefined
        ? [
              { before: 0, after: 0, isHeader: isGit || isPair || (isHeader && !isBinary) },
              { line, startsFile: isGit || (!isHeader && (isPair || isBinary)) },
          ]
        : [
              { before, after, isHeader: false },
              { line, hunk: { before: Number(start['before']) + Number(before === 0), after: Number(start['after']) + Number(after === 0) } },
          ];
};

const classifyLines = (lines: readonly string[]) =>
    Array.mapAccum(lines, { before: 0, after: 0, isHeader: false }, (state: ClassifierState, line, index): readonly [ClassifierState, ClassifiedLine] => {
        const tag = tagsBySign[line.charAt(0)] ?? 'Equal';
        const row: readonly [ClassifierState, ClassifiedLine] = line.startsWith('\\')
            ? [state, { line }]
            : [
                  { before: state.before - rowKinds[tag].before, after: state.after - rowKinds[tag].after, isHeader: false },
                  { line, row: { _tag: tag, text: line.slice(1) } },
              ];
        return state.before > 0 || state.after > 0 ? row : classifyHeader(state, line, lines[index + 1]);
    })[1];

const splitBefore = (lines: readonly ClassifiedLine[], starts: (line: ClassifiedLine) => boolean) => Iterator.from(Iterable.groupWith(lines, (_, next) => !starts(next))).filter(([first]) => starts(first));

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
    const hunks = splitBefore(lines, ({ hunk }) => hunk !== undefined)
        .flatMap(([{ hunk }, ...body]) =>
            Array.fromNullishOr(hunk).map((start) =>
                numberRows(
                    start,
                    body.flatMap(({ row }) => Array.fromNullishOr(row)),
                ),
            ),
        )
        .toArray();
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
    const files = splitBefore(lines, ({ startsFile }) => startsFile === true)
        .map(createFile)
        .toArray();
    return files.length > 0
        ? files
        : Array.match(
              Array.dropWhile(lines, ({ hunk }) => hunk === undefined),
              { onEmpty: () => [], onNonEmpty: (body) => [createFile(body)] },
          );
};

// --- [TEXTS] ---------------------------------------------------------------------------

const getHunks = Function.memoize((source: typeof Source.Type): readonly Hunk[] =>
    'file' in source
        ? source.file.hunks
        : TextDiff.hunks(TextDiff.lines(source.before, source.after), { context: source.context }).map(({ beforeStart, afterStart, lines }) =>
              numberRows(
                  { before: beforeStart + 1, after: afterStart + 1 },
                  lines.map(({ _tag, text }) => ({ _tag, text: text.replace(/\r?\n$/v, '') })),
              ),
          ),
);

const diffWords = (before: Row, after: Row): readonly (readonly [Row, Marks])[] => {
    const edits = TextDiff.diff(before.text.match(PIECES) ?? [], after.text.match(PIECES) ?? []);
    const count = (text: string) => text.replaceAll(/\s/gv, '').length;
    const common = edits.reduce((length, edit) => length + (edit._tag === 'Equal' ? count(edit.items.join('')) : 0), 0);
    const ranges = (side: 'Delete' | 'Insert'): Marks =>
        Array.getSomes(
            Array.mapAccum(
                edits.filter(({ _tag }) => _tag === 'Equal' || _tag === side),
                0,
                (start, { _tag, items }) => {
                    const text = items.join('');
                    const end = start + text.length;
                    return [end, _tag === side && text.trim() !== '' ? Option.some({ start, end, kind: rowKinds[side].label }) : Option.none()];
                },
            )[1],
        );
    return common > 0 && 2 * common >= Math.min(count(before.text), count(after.text))
        ? [
              [before, ranges('Delete')],
              [after, ranges('Insert')],
          ]
        : [];
};

// --- [ROWS] ----------------------------------------------------------------------------

const getAddress = ({ _tag, before, after }: Row): typeof Address.Type => (_tag === 'Delete' ? { side: 'before', line: before } : { side: 'after', line: after });

const getSideTexts = Function.memoize((source: typeof Source.Type) => {
    const joinRows = ({ rows }: Hunk, omittedTag: Tag) => rows.flatMap(({ _tag, text }) => (_tag === omittedTag ? [] : [text])).join('\n');
    return 'file' in source
        ? source.file.hunks.flatMap((hunk) => [
              { side: 'before' as const, first: hunk.before, code: joinRows(hunk, 'Insert') },
              { side: 'after' as const, first: hunk.after, code: joinRows(hunk, 'Delete') },
          ])
        : (['before', 'after'] as const).map((side) => ({ side, first: 1, code: source[side] }));
});

const arrange = Function.memoize((rows: readonly Row[]) => {
    const runs = Iterator.from(Iterable.groupWith(rows, (row, next) => (row._tag === 'Equal') === (next._tag === 'Equal')))
        .map((run) => {
            const sides = Array.groupBy(run, ({ _tag }) => _tag);
            return { first: run[0], before: sides.Delete ?? sides.Equal ?? [], after: sides.Insert ?? sides.Equal ?? [] };
        })
        .toArray();
    const changes = runs.flatMap(({ first, before, after }) => (first._tag === 'Equal' ? [] : [{ first, before: before.length, after: after.length }]));
    const pairs = runs.flatMap(({ before, after }) => Array.makeBy(Math.max(before.length, after.length), (index) => [before[index], after[index]] as const));
    const marks: MarksByRow = new Map(pairs.flatMap(([before, after]) => (before === undefined || after === undefined || before === after ? [] : diffWords(before, after))));
    return { changes, pairs, marks };
});

const getChanges = Function.memoize((source: typeof Source.Type) => getHunks(source).flatMap(({ rows }) => arrange(rows).changes));

const decideChange = (texts: typeof Texts.Type, change: ReturnType<typeof getChanges>[number], isKept: boolean): typeof Texts.Type => {
    const apply = (target: keyof Count, other: keyof Count) => {
        const lines = texts[target].split(/(?<=\n)/v);
        const start = change.first[target] - 1;
        const from = change.first[other] - 1;
        const part = texts[other].split(/(?<=\n)/v).slice(from, from + change[other]);
        return [...lines.slice(0, start), ...part, ...lines.slice(start + change[target])].join('');
    };
    return isKept ? { before: apply('before', 'after'), after: texts.after } : { before: texts.before, after: apply('after', 'before') };
};

const createSections = (source: typeof Source.Type, expandedGaps: HashSet.HashSet<number>) => {
    const allLines = 'file' in source ? [] : CodeLine.splitLines(source.after);
    const hunks = getHunks(source);
    return [...hunks, undefined].map((hunk, index) => {
        const last = hunks[index - 1]?.rows.at(-1);
        const from = last === undefined ? { before: 1, after: 1 } : advance(last, last._tag);
        const count = Math.max(0, (hunk?.after ?? ('file' in source ? from.after : allLines.length + 1)) - from.after);
        const isExpanded = HashSet.has(expandedGaps, from.after);
        const hiddenRows = isExpanded && count > 0 ? Array.makeBy(count, (offset): Row => ({ _tag: 'Equal', text: allLines[from.after - 1 + offset] ?? '', before: from.before + offset, after: from.after + offset })) : [];
        const { pairs, marks } = arrange(hunk?.rows ?? []);
        return { gap: count === 0 || isExpanded ? undefined : { from: from.after, count }, rows: [...hiddenRows, ...(hunk?.rows ?? [])], pairs: [...hiddenRows.map((row) => [row, row] as const), ...pairs], marks };
    });
};

const RootRef = Html.ref('CodeDiffRoot', 'section');

const ChangeRef = Html.ref('CodeDiffChange', 'div');

const Diff = Html.component({
    name: 'CodeDiff',
    props: Props,
    model: Schema.Struct({ expandedGaps: Schema.HashSet(Schema.Natural), decided: Schema.NullOr(Schema.Struct({ index: Schema.Natural, line: Schema.Natural, offset: Schema.Int })) }),
    message: Message,
    events: Events,
    reads: Localized.reads,
    queries: { sides: { queryMany: CodeBlock.HighlightCode, args: ({ props: { source, language } }) => Array.fromIterable(new Set(getSideTexts(source).map(({ code }) => code))).map((code) => ({ language, code })), restore: false } },
}).make({
    init: () => ({ expandedGaps: HashSet.empty<number>(), decided: null }),
    onPropsChange: ({ source }, previous) => (Equal.equals(source, previous.source) ? undefined : Message.SourceChanged()),
    update: {
        GapExpanded: ($, { from }) => $.evolve({ expandedGaps: HashSet.add(from) }).run(Command.asNoop(HtmlCommand.Focus.make({ ref: RootRef, options: { preventScroll: true } }))),
        LinePressed: ($, { address }) => $.emit(Events.LinePressed({ address })),
        FocusMoved: ($) => $.model,
        ChangeDecided: ($, { index, isKept }) => {
            const { source } = $.props;
            const changes = getChanges(source);
            const change = changes[index];
            return 'file' in source || change === undefined ? $.model : $.evolve({ decided: { index, line: change.first.after, offset: isKept ? 0 : change.before - change.after } }).emit(Events.ChangeDecided({ ...decideChange(source, change, isKept), isKept, remainingCount: changes.length - 1 }));
        },
        SourceChanged: ($) => {
            const { decided, expandedGaps } = $.model;
            const last = getChanges($.props.source).length - 1;
            return decided === null
                ? $.model
                : $.evolve({ decided: null, expandedGaps: HashSet.map(expandedGaps, (from) => (from > decided.line ? from + decided.offset : from)) }).run(
                      last < 0 ? HtmlCommand.focus(RootRef, () => Component.noop, { preventScroll: true }) : HtmlCommand.focus(ChangeRef.at(`${Math.min(decided.index, last)}`), () => Component.noop),
                  );
        },
    },
    parts: (p, { expandedGaps }) => {
        const { source, layout = 'unified', lineWrapping = layout === 'split', label, hasLineButtons, hasDecisions } = p.props;
        const text = messages(p.reads.locale);
        const linesByCode = new Map(p.queries.sides.map(({ args, result }) => [args.code, Option.getOrElse(AsyncResult.value(result), (): readonly Line[] => [])] as const));
        const sections = createSections(source, expandedGaps);
        const changes = hasDecisions ? getChanges(source) : [];
        const digits = `${sections.reduce((most, { rows }) => rows.reduce((last, { before, after }) => Math.max(last, before, after), most), 1)}`.length;
        return {
            changeIndexes: new Map(changes.map(({ first }, index) => [first, index] as const)),
            sections,
            layout,
            text,
            getHighlightedLine: ({ side, line }: typeof Address.Type, rowText: string): Line => {
                const sideText = getSideTexts(source).findLast((candidate) => candidate.side === side && candidate.first <= line);
                const highlightedLine = sideText === undefined ? undefined : linesByCode.get(sideText.code)?.[line - sideText.first];
                return highlightedLine !== undefined && CodeLine.toText(highlightedLine) === rowText ? highlightedLine : CodeLine.fromText(rowText);
            },
            root: p.part('section', (b) => {
                const section = b.ref(RootRef).attrs({ class: 'part-CodeDiff', role: hasLineButtons || hasDecisions ? 'group' : 'region', tabindex: '0', translate: 'no', dir: 'ltr', 'aria-label': label, 'data-layout': layout, 'data-line-wrapping': lineWrapping ? '' : undefined, style: `--digits:${digits}` });
                return hasLineButtons ? section.onMount(RovingFocus({}).pipe(Mount.map(() => Message.FocusMoved()))) : section;
            }),
            gap: 'file' in source ? undefined : p.part('button', (b, { from }: { readonly from: number }) => b.attrs({ class: 'part-CodeDiff-expand', type: 'button' }).on('click', Message.GapExpanded({ from }))),
            changeGroup: p.part('div', (b, index: number) =>
                b
                    .ref(ChangeRef.at(`${index}`))
                    .attrs({ class: 'part-CodeDiff-change', role: 'group', tabindex: '-1', translate: 'yes', dir: 'auto', 'aria-label': text.change({ position: index + 1, count: changes.length }) })
                    .on('keydown', ({ key, ctrl, meta }) => (ctrl || meta ? Option.getOrUndefined(Option.map(Record.get(decisionKeys, key), (isKept) => Message.ChangeDecided({ index, isKept }))) : undefined), { preventDefault: true }),
            ),
            decisionButton: p.part('button', (b, { index, isKept }: { readonly index: number; readonly isKept: boolean }) => b.attr('type', 'button').on('click', Message.ChangeDecided({ index, isKept }))),
            lineButton: hasLineButtons
                ? p.part('button', (b, { address, tag }: { readonly address: typeof Address.Type; readonly tag: Tag }) =>
                      b.attrs({ class: 'part-CodeDiff-lineButton', type: 'button', 'aria-label': text[tag](address.line), [RovingFocus.item]: `${address.side}-${address.line}` }).on('click', Message.LinePressed({ address })),
                  )
                : undefined,
        };
    },
});

const renderDiff = <Msg>(
    h: Html.H<Msg>,
    { layout, sections, changeIndexes, text, getHighlightedLine, root, gap, changeGroup, decisionButton, lineButton }: Parameters<NonNullable<Parameters<typeof Diff>[1]['view']>>[0],
    renderAnnotation: ((address: typeof Address.Type) => View.Content<Msg> | undefined) | undefined,
) => {
    const renderRow = (row: Row, address: typeof Address.Type, marks: MarksByRow, sides: readonly ('before' | 'after')[]) => {
        const { element, change, label } = rowKinds[row._tag];
        const numbers = sides.map((side) => h.span.attrs({ class: 'part-CodeDiff-number', 'data-line': change === undefined || address.side === side ? `${row[side]}` : undefined }));
        return h[element]
            .attrs({ class: 'part-CodeDiff-row', 'data-change': change })
            .children([
                lineButton === undefined ? h.span.attrs({ class: 'part-CodeDiff-numbers' }).children(numbers) : lineButton(h.button, { address, tag: row._tag }).children(numbers),
                label === undefined ? undefined : h.span.attrs({ class: 'part-CodeDiff-changeLabel', 'data-visually-hidden': '' }).children(text[label]),
                h.code.attrs({ class: 'part-CodeDiff-content' }).children(CodeLine.render(h, getHighlightedLine(address, row.text), marks.get(row) ?? []).segments),
            ]);
    };
    const renderDecision = (row: Row | undefined) =>
        UndefinedOr.map(row === undefined ? undefined : changeIndexes.get(row), (index) =>
            changeGroup(h.div, index).children(
                h.span.attr('aria-hidden', 'true').children(text.change({ position: index + 1, count: changeIndexes.size })),
                decisionButton(Part(h.button.attr('aria-keyshortcuts', 'Control+Enter Meta+Enter'), 'button', { size: 'xs', variant: 'outline' }), { index, isKept: true }).children(text.keep),
                decisionButton(Part(h.button.attr('aria-keyshortcuts', 'Control+Backspace Meta+Backspace'), 'button', { size: 'xs', variant: 'ghost' }), { index, isKept: false }).children(text.undo),
            ),
        );
    const renderPair = ([before, after]: readonly [Row | undefined, Row | undefined], marks: MarksByRow) => {
        const renderCell = (row: Row | undefined, side: 'before' | 'after') => (row === undefined ? h.div.attrs({ class: 'part-CodeDiff-row', 'data-change': 'none' }) : renderRow(row, { side, line: row[side] }, marks, [side]));
        const annotatedRows = Array.dedupeWith([before, after].filter(Predicate.isNotUndefined), (one, other) => one === other);
        return [...annotatedRows.map(renderDecision), renderCell(before, 'before'), renderCell(after, 'after'), ...annotatedRows.map((row) => renderAnnotation?.(getAddress(row)))];
    };
    return root(h.section).children(
        sections.flatMap(({ gap: hiddenRange, rows, marks, pairs }) => [
            hiddenRange === undefined ? undefined : (gap?.(h.button, hiddenRange) ?? h.div.attrs({ class: 'part-CodeDiff-expand' })).children(text.unchanged(hiddenRange.count)),
            ...(layout === 'split' ? pairs.flatMap((pair) => renderPair(pair, marks)) : rows.flatMap((row) => [renderDecision(row), renderRow(row, getAddress(row), marks, ['before', 'after']), renderAnnotation?.(getAddress(row))])),
        ]),
    );
};

const CodeDiff = Object.assign(
    <Msg>(
        h: Html.H<Msg>,
        options: Omit<typeof Props.Type, 'source' | 'hasLineButtons' | 'hasDecisions'> &
            (Extract<typeof Source.Type, { readonly file: unknown }> | (Extract<typeof Source.Type, { readonly before: string }> & { readonly onDecide?: (decision: typeof Decision.Type) => Msg })) & {
                readonly key?: string;
                readonly onLinePress?: (address: typeof Address.Type) => Msg;
                readonly renderAnnotation?: (address: typeof Address.Type) => View.Content<Msg> | undefined;
            },
    ) => {
        const { key, label, language, layout, lineWrapping, onLinePress, renderAnnotation } = options;
        const onDecide = 'file' in options ? undefined : options.onDecide;
        const source = 'file' in options ? { file: options.file } : { before: options.before, after: options.after, ...(options.context !== undefined && { context: options.context }) };
        return Diff(h, {
            ...(key !== undefined && { key }),
            props: { source, label, language, hasLineButtons: onLinePress !== undefined, hasDecisions: onDecide !== undefined, ...(layout !== undefined && { layout }), ...(lineWrapping !== undefined && { lineWrapping }) },
            onEmit: { LinePressed: ({ address }) => onLinePress?.(address), ChangeDecided: ({ before, after, isKept, remainingCount }) => onDecide?.({ before, after, isKept, remainingCount }) },
            view: (parts) => renderDiff(h, parts, renderAnnotation),
        });
    },
    { File: PatchFile, parsePatch },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { CodeDiff };
