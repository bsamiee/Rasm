import type { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { Array, Effect, Function, Match, Option, Record, Schema, Stream } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { Command, Mount, Query, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlMount } from 'effect/ui/html';
import { Ansi } from '#/code/ansi';
import { CodeHighlighter } from '#/code/highlighter';
import { CodeLine } from '#/code/line';
import { UiError } from '#/errors';
import { LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const NOTE = /\[!code (?<name>\+\+|--|\w+)(?::(?<value>(?:\\.|[^\[\]])+))?\]/giv;

const RANGES = /(?:^|\s)(?:(?<name>\w+)=)?\{(?<lines>[\d,\-]+)\}/gv;

const WORDS = /(?:^|\s)\/(?<word>(?:\\.|[^\/])+)\//gv;

const OPTIONS = /(?:^|\s)(?<name>[\w\-]+)(?:=(?:"(?<double>[^"]*)"|'(?<single>[^']*)'|(?<bare>[^\s"'\{]+)))?(?=\s|$)/gv;

const commentOpeners = ['{/*', '/*', '<!--', '//', '#', '--', ';;', ';', '%'];

const commentClosers = new Set(['', '*/}', '*/', '-->']);

const markKindsByName: Record.ReadonlyRecord<string, (typeof CodeLine.Mark.Kind)['Type']> = { '++': 'inserted', '--': 'deleted', add: 'inserted', remove: 'deleted', highlight: 'highlighted', hl: 'highlighted', focus: 'focused', error: 'error', warning: 'warning', info: 'info' };

const messages = translate(
    'en',
    { code: 'Code', copy: 'Copy', copied: 'Copied', failed: 'Not copied. Select the text and copy it yourself.', expand: (count: number, format: Format) => `Show all ${format.number(count)} lines`, scrollToEnd: 'Go to the end' },
    {
        ar: { code: 'نص برمجي', copy: 'نسخ', copied: 'تم النسخ', failed: 'لم يتم النسخ. حدد النص وانسخه بنفسك.', expand: (count, format) => `عرض كل الأسطر (${format.number(count)})`, scrollToEnd: 'الانتقال إلى النهاية' },
        fa: { code: 'کد', copy: 'کپی', copied: 'کپی شد', failed: 'کپی نشد. متن را انتخاب و خودتان کپی کنید.', expand: (count, format) => `نمایش هر ${format.number(count)} خط`, scrollToEnd: 'رفتن به پایان' },
    },
);

// --- [TYPES] ---------------------------------------------------------------------------

type Line = typeof CodeLine.Type;

type Marks = readonly (typeof CodeLine.Mark.Type)[];

class HighlightCode extends Query.Service<HighlightCode>()('code/HighlightCode', { args: { language: Schema.String, code: Schema.String }, success: Schema.Array(CodeLine), error: UiError, staleTime: 'Infinity', idleTimeToLive: 0 }) {
    static readonly layer = this.toLayer(
        Effect.map(
            CodeHighlighter,
            ({ highlight }) =>
                ({ language, code }: { readonly language: string; readonly code: string }) =>
                    Effect.tapError(highlight(language, code), Effect.logWarning),
        ),
    );
}

const CopyState = Schema.Literals(['idle', 'copied', 'failed']);

class CopyText extends Command.Service<CopyText>()('code/CopyText', { args: { text: Schema.String }, success: CopyState }) {
    static readonly layer = this.toLayer(({ text }) => Effect.match(Effect.tryPromise({ try: () => navigator.clipboard.writeText(text), catch: UiError.from({ _tag: 'Rejected' }, 'clipboard') }), { onFailure: () => 'failed' as const, onSuccess: () => 'copied' as const }));
}

const Message = UiSchema.TaggedEnum({ CopyPressed: {}, CopySettled: { copyState: CopyState }, CopyBlurred: {}, Expanded: {}, EndPressed: {}, FollowChanged: { followsEnd: Schema.Boolean } });

const Props = Schema.Struct({
    code: Schema.String,
    language: Schema.optionalKey(Schema.String),
    meta: Schema.optionalKey(Schema.String),
    label: Schema.optionalKey(Schema.String),
    marks: Schema.optionalKey(Schema.Array(CodeLine.Mark)),
    lineNumbers: Schema.optionalKey(Schema.Union([Schema.Boolean, Schema.Natural])),
    lineWrapping: Schema.optionalKey(Schema.Boolean),
    collapsed: Schema.optionalKey(Schema.Struct({ lineCount: Schema.Natural, from: Schema.optionalKey(Schema.Literals(['start', 'end'])) })),
    streaming: Schema.optionalKey(Schema.Boolean),
});

// --- [NOTATION] ------------------------------------------------------------------------

const unescape = (text: string) => text.replaceAll(/\\(?<escaped>.)/gv, '$<escaped>');

const parseNotes = (text: string) => {
    const matches = text.matchAll(NOTE).toArray();
    const first = Math.max(
        0,
        matches.findLastIndex(({ index: position }, index) => text.slice((matches[index - 1]?.index ?? 0) + (matches[index - 1]?.[0].length ?? 0), position).trim() !== ''),
    );
    const last = matches.at(-1);
    const isNote = last !== undefined && commentClosers.has(text.slice(last.index + last[0].length).trim());
    const code = text.slice(0, matches[first]?.index).trimEnd();
    const opener = commentOpeners.find((delimiter) => code.endsWith(delimiter)) ?? '';
    return isNote ? { code: code.slice(0, code.length - opener.length).trimEnd(), notes: matches.slice(first) } : { code: text, notes: [] };
};

const createWordMarks = (code: string, value: string, line: number): Marks => {
    const { word = value, count = '' } = /^(?<word>(?:\\.|[^:])+)(?::(?<count>\d+))?$/v.exec(value)?.groups ?? {};
    const lines = CodeLine.Mark.fromLines(code, { from: line, to: count === '' ? Number.POSITIVE_INFINITY : line + Number(count) - 1, kind: 'highlighted' });
    return CodeLine.Mark.fromText(code, unescape(word), 'highlighted').filter(({ start, end }) => lines.some((range) => start >= range.start && end <= range.end));
};

const createLineMarks = (code: string, name: string, from: number, to: number): Marks => Option.toArray(Record.get(markKindsByName, name)).flatMap((kind) => CodeLine.Mark.fromLines(code, { from, to, kind }));

const parseCommentNotation = (source: string): { readonly code: string; readonly marks: Marks } => {
    const lines = CodeLine.splitLines(source).map(parseNotes);
    const isOnOwnLine = ({ code, notes }: (typeof lines)[number]) => notes.length > 0 && code.trim() === '';
    const codeLines = lines.filter((line) => !isOnOwnLine(line));
    const code = codeLines.map((line) => line.code.replaceAll(String.raw`[\!code`, '[!code')).join('\n');
    const [, notes] = Array.mapAccum(lines, 1, (number, line) => [number + (isOnOwnLine(line) ? 0 : 1), line.notes.map(({ groups = {} }) => ({ name: groups['name']?.toLowerCase() ?? '', value: groups['value'] ?? '1', number, last: number - (isOnOwnLine(line) ? 1 : 0) }))]);
    const { open, marks } = notes.flat().reduce<{ readonly open: readonly { readonly name: string; readonly line: number }[]; readonly marks: Marks }>(
        (state, { name, value, number, last }) => {
            const openNote = state.open.findLast((note) => note.name === name);
            return Match.value(value.toLowerCase()).pipe(
                Match.when('start', () => ({ ...state, open: [...state.open, { name, line: number }] })),
                Match.when('end', () => ({ open: state.open.filter((note) => note !== openNote), marks: [...state.marks, ...Array.fromNullishOr(openNote).flatMap(({ line }) => createLineMarks(code, name, line, last))] })),
                Match.orElse(() => ({ ...state, marks: [...state.marks, ...(name === 'word' ? createWordMarks(code, value, number) : createLineMarks(code, name, number, number + Number(value) - 1))] })),
            );
        },
        { open: [], marks: [] },
    );
    return { code, marks: [...marks, ...open.flatMap(({ name, line }) => createLineMarks(code, name, line, codeLines.length))] };
};

const parseFenceMeta = (meta: string, code: string) => ({
    marks: [
        ...meta.matchAll(RANGES).flatMap(({ groups = {} }) =>
            (groups['lines'] ?? '').split(',').flatMap((range) => {
                const [from = '', to = from] = range.split('-');
                return createLineMarks(code, groups['name'] ?? 'highlight', Number(from), Number(to));
            }),
        ),
        ...meta.matchAll(WORDS).flatMap(({ groups = {} }) => CodeLine.Mark.fromText(code, unescape(groups['word'] ?? ''), 'highlighted')),
    ],
    title: meta
        .replaceAll(RANGES, ' ')
        .replaceAll(WORDS, ' ')
        .matchAll(OPTIONS)
        .find(({ groups = {} }) => groups['name'] === 'title')?.groups,
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const CodeRef = Html.ref('CodeBlockCode', 'pre');

const focusCode = Command.asNoop(HtmlCommand.Focus.make({ ref: CodeRef, options: { preventScroll: true } }));

const getText = Function.memoize((line: Line): string => line.map(([text]) => text).join(''));

const parseSource = ({ code, language = '', meta }: Pick<typeof Props.Type, 'code' | 'language' | 'meta'>) => (meta === undefined ? { language, code, marks: [] } : { language, ...parseCommentNotation(code) });

const getHighlightArgs = ({ streaming = false, ...props }: typeof Props.Type) => {
    const { language, code } = parseSource(props);
    return { language, code: streaming && language !== 'ansi' ? code.slice(0, code.lastIndexOf('\n') + 1) : code };
};

const reconcileLines = (previousLines: readonly Line[], { language, code }: ReturnType<typeof parseSource>): readonly Line[] =>
    CodeLine.splitLines(code).map((source, index) => {
        const text = language === 'ansi' ? Ansi.toPlainText(source) : source;
        const line = previousLines[index] ?? CodeLine.fromText('');
        const unchangedLine = text.startsWith(getText(line)) ? line : CodeLine.fromText('');
        const addedLine = CodeLine.fromText(text.slice(getText(unchangedLine).length));
        return addedLine.length === 0 ? unchangedLine : [...unchangedLine, ...addedLine];
    });

const FollowEnd = Mount.makeStream('CodeBlockEnd', { args: { followsEnd: Schema.Boolean } }, (node: HTMLElement, args, changes) => {
    type ScrollState = { readonly followsEnd: boolean; readonly top: number };
    const distanceToEnd = () => node.scrollHeight - node.clientHeight - node.scrollTop;
    const isNear = () => distanceToEnd() <= Math.max(1, Number.parseFloat(getComputedStyle(node).lineHeight) || 0);
    const scrollTo = (followsEnd: boolean): ScrollState => {
        node.scrollTo({ top: followsEnd ? node.scrollHeight : node.scrollTop, behavior: 'instant' });
        return { followsEnd, top: node.scrollTop };
    };
    const isFollowing = ({ followsEnd, top }: ScrollState) => followsEnd && (node.scrollTop >= top - 1 || distanceToEnd() <= 1);
    const updateFollowing = (state: ScrollState, followsEnd: boolean): ScrollState => ({ followsEnd, top: isFollowing(state) ? node.scrollTop : state.top });
    const resizes = Stream.mergeAll([node, ...node.children].map(HtmlMount.size), { concurrency: 'unbounded' });
    return Stream.mergeAll<(state: ScrollState) => ScrollState, never, never>(
        [
            Stream.map(resizes, () => (state) => scrollTo(isFollowing(state) || distanceToEnd() < 1)),
            Stream.map(Stream.fromEventListener(node, 'scroll', { passive: true }), () => (state) => updateFollowing(state, isFollowing(state))),
            Stream.map(Stream.fromEventListener(node, 'scrollend', { passive: true }), () => (state) => updateFollowing(state, isFollowing(state) || isNear())),
            Stream.map(
                changes,
                ({ followsEnd }) =>
                    () =>
                        scrollTo(followsEnd),
            ),
        ],
        { concurrency: 'unbounded' },
    ).pipe(
        Stream.mapAccum(
            () => scrollTo(args.followsEnd || distanceToEnd() < 1),
            (state, transition) => {
                const next = transition(state);
                return [next, [next.followsEnd]];
            },
        ),
        Stream.changes,
    );
});

const renderLine = <Msg>(h: Html.H<Msg>, line: Line, marks: Marks, number: number, isLast: boolean) => {
    const { mark, segments } = CodeLine.render(h, line, marks);
    return h.span.attrs({ part: 'CodeBlock-line', 'data-line': `${number}`, 'data-mark': mark }).children([...segments, isLast ? '' : '\n']);
};

const renderChunk = <Msg>(h: Html.H<Msg>, lines: readonly Line[], marks: readonly Marks[], start: number, isEnd: boolean) =>
    h.span.attrs({ part: 'CodeBlock-chunk', style: `--lines:${lines.length}` }).children(lines.map((line, index) => h.lazy(renderLine, line, marks[index] ?? [], start + index, isEnd && index === lines.length - 1)));

const Block = Html.component({
    name: 'CodeBlock',
    props: Props,
    model: Schema.Struct({ copyState: CopyState, isExpanded: Schema.Boolean, followsEnd: Schema.Boolean }),
    message: Message,
    reads: { locale: { provider: LocaleProvider, optional: true } },
    queries: { lines: { query: HighlightCode, args: ({ props }) => getHighlightArgs(props), restore: false } },
}).make({
    init: () => ({ copyState: 'idle' as const, isExpanded: false, followsEnd: true }),
    update: {
        CopyPressed: ($) => {
            const { language, code } = parseSource($.props);
            return $.run(Command.map(CopyText.make({ text: language === 'ansi' ? CodeLine.splitLines(code).map(Ansi.toPlainText).join('\n') : code }), (copyState) => Message.CopySettled({ copyState })));
        },
        CopySettled: ($, { copyState }) => $.evolve({ copyState: () => copyState }),
        CopyBlurred: ($) => $.evolve({ copyState: () => 'idle' as const }),
        Expanded: ($) => $.evolve({ isExpanded: () => true }).run(focusCode),
        EndPressed: ($) => $.evolve({ followsEnd: () => true }).run(focusCode),
        FollowChanged: ($, { followsEnd }) => $.evolve({ followsEnd: () => followsEnd }),
    },
    view: (h, { copyState, isExpanded, followsEnd }) => {
        const { meta = '', label, marks = [], lineNumbers = false, lineWrapping = false, collapsed, streaming = false } = h.props;
        const text = messages(h.reads.locale);
        const source = parseSource(h.props);
        const fence = parseFenceMeta(meta, source.code);
        const lines = reconcileLines(
            Option.getOrElse(AsyncResult.value(h.queries.lines), (): readonly Line[] => []),
            source,
        );
        const marksByLine = CodeLine.groupMarks(source.code, [...marks, ...source.marks, ...fence.marks]);
        const hiddenCount = collapsed === undefined || isExpanded ? 0 : Math.max(0, lines.length - collapsed.lineCount);
        const startIndex = collapsed?.from === 'end' ? hiddenCount : 0;
        const end = startIndex + lines.length - hiddenCount;
        const first = (typeof lineNumbers === 'number' ? lineNumbers : 1) + startIndex;
        const chunkSize = 2 ** Math.floor(Math.log2(Math.max(1, lines.length)) / 2);
        const title = label ?? fence.title?.['double'] ?? fence.title?.['single'] ?? fence.title?.['bare'];
        const expandButton = hiddenCount === 0 ? undefined : h.button.key('all').attrs({ part: 'CodeBlock-expand', type: 'button' }).on('click', Message.Expanded()).children(text.expand(lines.length));
        const code = h.code.children(
            Array.zip(Array.chunksOf(lines.slice(startIndex, end), chunkSize), Array.chunksOf(marksByLine.slice(startIndex, end), chunkSize)).map(([chunk, chunkMarks], index, chunks) =>
                h.span
                    .key(`${index}`)
                    .attrs({ part: 'CodeBlock-chunkSlot' })
                    .children(h.lazy(renderChunk, chunk, chunkMarks, first + index * chunkSize, index === chunks.length - 1)),
            ),
        );
        const pre = h.pre
            .key('code')
            .ref(CodeRef)
            .attrs({
                part: 'CodeBlock-code',
                role: 'group',
                tabindex: '0',
                translate: 'no',
                dir: 'ltr',
                'data-line-numbers': lineNumbers === false ? undefined : '',
                'data-line-wrapping': lineWrapping ? '' : undefined,
                'data-streaming': streaming ? '' : undefined,
                'aria-label': title ?? text.code,
                'aria-busy': streaming ? 'true' : undefined,
                style: `--digits:${`${first + end - startIndex - 1}`.length}`,
            })
            .children(code);
        return h.figure.attrs({ part: 'CodeBlock', 'data-language': source.language }).children([
            title === undefined ? undefined : h.figcaption.key('name').attrs({ part: 'CodeBlock-name' }).children(title),
            h.button.key('copy').attrs({ part: 'CodeBlock-copy', type: 'button', 'aria-label': text.copy, 'data-copy-state': copyState }).on('click', Message.CopyPressed()).on('blur', Message.CopyBlurred()),
            h.span
                .key('status')
                .attrs({ part: 'CodeBlock-status', role: 'status' })
                .children(copyState === 'idle' ? '' : text[copyState]),
            collapsed?.from === 'end' ? expandButton : undefined,
            streaming ? pre.onMount(FollowEnd({ followsEnd }).pipe(Mount.map((isFollowing) => Message.FollowChanged({ followsEnd: isFollowing })))) : pre,
            streaming && !followsEnd ? h.button.key('end').attrs({ part: 'CodeBlock-scrollToEnd', type: 'button' }).on('click', Message.EndPressed()).children(text.scrollToEnd) : undefined,
            collapsed?.from === 'end' ? undefined : expandButton,
        ]);
    },
});

const CodeBlock = Object.assign(<Msg>(h: Html.H<Msg>, { key, ...props }: typeof Props.Type & { readonly key?: string }) => Block(h, { ...(key !== undefined && { key }), props }), { HighlightCode, CopyText });

// --- [EXPORTS] -------------------------------------------------------------------------

export { CodeBlock };
