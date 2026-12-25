import { closeBrackets, closeBracketsKeymap } from '@codemirror/autocomplete';
import { defaultKeymap, indentLess, indentMore, insertTab } from '@codemirror/commands';
import { bracketMatching, codeFolding, foldedRanges, foldEffect, foldGutter, foldKeymap, foldService, indentService, indentUnit, unfoldEffect } from '@codemirror/language';
import { highlightSelectionMatches, search, searchKeymap } from '@codemirror/search';
import { Compartment, countColumn, EditorSelection, EditorState, type Extension, RangeSet, RangeValue, StateEffect, StateField, type Text } from '@codemirror/state';
import { type Command, crosshairCursor, Decoration, type DecorationSet, drawSelection, dropCursor, EditorView, gutter, GutterMarker, highlightActiveLine, highlightActiveLineGutter, highlightSpecialChars, keymap, lineNumbers, placeholder, rectangularSelection, ViewPlugin, type ViewUpdate } from '@codemirror/view';
import type { Locale } from '@rasm/intl/locale';
import { translate } from '@rasm/intl/translate';
import { Array, Effect, Equal, Match, Number, Option, Order, Queue, Record, Stream, Struct, TextDiff } from 'effect';
import { CodeDocument } from '#/code/document';
import { EditorProps } from '#/code/editor-props';
import { CodeHighlighter } from '#/code/highlighter';
import { CodeLine } from '#/code/line';
import { UiError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const lineComments = ['//', '#', '--', ';', '%', '!', "'"];

const blockComments = [
    ['/*', '*/'],
    ['<!--', '-->'],
    ['(*', '*)'],
    ['{-', '-}'],
] as const;

const phrases = translate(
    'en',
    {
        Find: 'Find',
        Replace: 'Replace',
        next: 'Next',
        previous: 'Previous',
        all: 'Select all',
        'match case': 'Match case',
        regexp: 'Pattern',
        'by word': 'Whole words',
        replace: 'Replace',
        'replace all': 'Replace all',
        close: 'Close',
        'current match': 'Current match',
        'on line': 'on line',
        'replaced match on line $': 'Replaced match on line $',
        'replaced $ matches': 'Replaced $ matches',
        'Go to line': 'Go to line',
        go: 'Go',
        'Selection deleted': 'Selection deleted',
        'Folded lines': 'Folded lines',
        'Unfolded lines': 'Unfolded lines',
        to: 'to',
        'folded code': 'Folded code',
        unfold: 'Unfold',
        'Fold line': 'Fold line',
        'Unfold line': 'Unfold line',
        'Control character': 'Control character',
        'Tab indents': 'Tab indents. Press Escape, then Tab to leave.',
    },
    {
        ar: {
            Find: 'بحث',
            Replace: 'استبدال',
            next: 'التالي',
            previous: 'السابق',
            all: 'تحديد الكل',
            'match case': 'مطابقة حالة الأحرف',
            regexp: 'نمط',
            'by word': 'كلمات كاملة',
            replace: 'استبدال',
            'replace all': 'استبدال الكل',
            close: 'إغلاق',
            'current match': 'المطابقة الحالية',
            'on line': 'في السطر',
            'replaced match on line $': 'تم استبدال المطابقة في السطر $',
            'replaced $ matches': 'تم استبدال $ من المطابقات',
            'Go to line': 'الانتقال إلى السطر',
            go: 'انتقال',
            'Selection deleted': 'تم حذف التحديد',
            'Folded lines': 'أسطر مطوية',
            'Unfolded lines': 'أسطر مبسوطة',
            to: 'إلى',
            'folded code': 'نص برمجي مطوي',
            unfold: 'بسط',
            'Fold line': 'طي السطر',
            'Unfold line': 'بسط السطر',
            'Control character': 'حرف تحكم',
            'Tab indents': 'يضيف مفتاح Tab مسافة بادئة. اضغط Escape ثم Tab للمغادرة.',
        },
        fa: {
            Find: 'یافتن',
            Replace: 'جایگزینی',
            next: 'بعدی',
            previous: 'قبلی',
            all: 'انتخاب همه',
            'match case': 'تطبیق کوچکی و بزرگی حروف',
            regexp: 'الگو',
            'by word': 'واژه کامل',
            replace: 'جایگزینی',
            'replace all': 'جایگزینی همه',
            close: 'بستن',
            'current match': 'مورد فعلی',
            'on line': 'در خط',
            'replaced match on line $': 'مورد خط $ جایگزین شد',
            'replaced $ matches': '$ مورد جایگزین شد',
            'Go to line': 'رفتن به خط',
            go: 'برو',
            'Selection deleted': 'متن انتخاب‌شده حذف شد',
            'Folded lines': 'خط‌های بسته‌شده',
            'Unfolded lines': 'خط‌های بازشده',
            to: 'تا',
            'folded code': 'کد بسته‌شده',
            unfold: 'باز کردن',
            'Fold line': 'بستن خط',
            'Unfold line': 'باز کردن خط',
            'Control character': 'نویسه کنترلی',
            'Tab indents': 'کلید Tab تورفتگی می‌دهد. برای خروج Escape و سپس Tab را بزنید.',
        },
    },
);

// --- [TYPES] ---------------------------------------------------------------------------

type Line = typeof CodeLine.Type;

type Marks = readonly (typeof CodeLine.Mark.Type)[];

type Props = typeof EditorProps.Type & { readonly locale?: Locale };

type Event = typeof EditorProps.Event.Type;

class MarkRange extends RangeValue {
    readonly kind: (typeof CodeLine.Mark.Kind)['Type'];
    constructor(kind: (typeof CodeLine.Mark.Kind)['Type']) {
        super();
        this.kind = kind;
    }
    override eq(other: RangeValue): boolean {
        return other instanceof MarkRange && other.kind === this.kind;
    }
}

class LineMarker extends GutterMarker {
    override readonly elementClass: string;
    constructor(elementClass: string) {
        super();
        this.elementClass = elementClass;
    }
}

// --- [STATE] ---------------------------------------------------------------------------

const breakpointMarker = new LineMarker('cm-breakpoint');

const changeMarkers = { inserted: new LineMarker('cm-inserted'), changed: new LineMarker('cm-changed'), deleted: new LineMarker('cm-deleted') } as const;

const setHighlightedLines = StateEffect.define<{ readonly doc: Text; readonly lines: readonly Line[] }>();

const setMarks = StateEffect.define<readonly Marks[]>();

const setChangeMarkers = StateEffect.define<RangeSet<LineMarker>>();

const updateBreakpoints = StateEffect.define<(lines: readonly number[]) => readonly number[]>();

const setTabReleased = StateEffect.define<boolean>();

const highlightedLines = StateField.define<{ readonly doc: Text; readonly lines: readonly Line[] } | undefined>({ create: () => undefined, update: (current, { effects }) => effects.reduce((last, effect) => (effect.is(setHighlightedLines) ? effect.value : last), current) });

const markField = StateField.define<RangeSet<MarkRange>>({
    create: () => RangeSet.empty,
    update: (current, { changes, effects, newDoc }) => {
        const createRanges = (rows: readonly Marks[]) =>
            rows.slice(0, newDoc.lines).flatMap((lineMarks, index) => {
                const { from, to } = newDoc.line(index + 1);
                return lineMarks.map(({ start, end, kind }) => new MarkRange(kind).range(Math.min(from + start, to), Math.min(from + end, to)));
            });
        return effects.reduce((last, effect) => (effect.is(setMarks) ? RangeSet.of(createRanges(effect.value), true) : last), current.map(changes));
    },
});

const changeMarkerField = StateField.define<RangeSet<LineMarker>>({ create: () => RangeSet.empty, update: (current, { changes, effects }) => effects.reduce((last, effect) => (effect.is(setChangeMarkers) ? effect.value : last), current.map(changes)) });

const getBreakpointLines = (state: EditorState): readonly number[] => Array.dedupe(CodeDocument.toRanges(state.field(breakpointField)).map(({ from }) => state.doc.lineAt(from).number));

const breakpointField: StateField<RangeSet<LineMarker>> = StateField.define<RangeSet<LineMarker>>({
    create: () => RangeSet.empty,
    update: (current, { changes, effects, newDoc }) =>
        effects.reduce((last, effect) => {
            const lines = CodeDocument.toRanges(last).map(({ from }) => newDoc.lineAt(from).number);
            const lineNumbersToMark = effect.is(updateBreakpoints) ? effect.value(lines).filter(Number.between({ minimum: 1, maximum: newDoc.lines })) : lines;
            return effect.is(updateBreakpoints)
                ? RangeSet.of(
                      lineNumbersToMark.map((line) => breakpointMarker.range(newDoc.line(line).from)),
                      true,
                  )
                : last;
        }, current.map(changes)),
});

const tabReleased = StateField.define<boolean>({ create: () => false, update: (current, { effects, docChanged, selection }) => effects.reduce((last, effect) => (effect.is(setTabReleased) ? effect.value : last), current && !docChanged && selection === undefined) });

// --- [PAINT] ---------------------------------------------------------------------------

const createDecorations = ({ state, visibleRanges }: EditorView): DecorationSet => {
    const lines = state.field(highlightedLines)?.lines ?? [];
    const markRanges = state.field(markField);
    const visibleLines = Array.dedupe(visibleRanges.flatMap(({ from, to }) => Array.range(state.doc.lineAt(from).number, state.doc.lineAt(to).number)));
    return Decoration.set(
        visibleLines.flatMap((number) => {
            const { from, to, text } = state.doc.line(number);
            const lineMarks = CodeDocument.toRanges(markRanges, from, to).map(({ from: start, to: end, value: { kind } }) => ({ start, end, kind }));
            const { markKinds, segments } = CodeLine.segment(lines[number - 1] ?? CodeLine.fromText(text), CodeLine.Mark.clip(lineMarks, from, to));
            const [, parts] = Array.mapAccum(segments, from, (start, { text: segmentText, style, markKinds: segmentMarks }) => {
                const end = start + segmentText.length;
                const attributes = { ...(typeof style === 'string' && { 'data-syntax': style }), ...(segmentMarks.length > 0 && { 'data-mark': segmentMarks.join(' ') }) };
                return [end, Struct.keys(attributes).length === 0 ? [] : [Decoration.mark({ attributes }).range(start, end)]];
            });
            return [...(markKinds.length === 0 ? [] : [Decoration.line({ attributes: { 'data-mark': markKinds.join(' ') } }).range(from)]), ...parts.flat()];
        }),
    );
};

const highlightPlugin = ViewPlugin.fromClass(
    class {
        decorations: DecorationSet;
        constructor(view: EditorView) {
            this.decorations = createDecorations(view);
        }
        update({ view, state, startState, changes, docChanged, viewportChanged }: ViewUpdate): void {
            const highlightedRanges = state.field(highlightedLines);
            const isCurrent = highlightedRanges === undefined || highlightedRanges.doc.eq(state.doc);
            const hasChanged = docChanged || viewportChanged || highlightedRanges !== startState.field(highlightedLines) || state.field(markField) !== startState.field(markField);
            this.decorations = hasChanged && isCurrent ? createDecorations(view) : this.decorations.map(changes);
        }
    },
    { decorations: ({ decorations }) => decorations },
);

type LineCounter = { readonly line: number; readonly deletedCount: number };

const countEdit: Record.ReadonlyRecord<TextDiff.Edit<string>['_tag'], (counter: LineCounter, length: number) => readonly [LineCounter, readonly { readonly line: number; readonly marker: LineMarker }[]]> = {
    Equal: ({ line, deletedCount }, length) => [{ line: line + length, deletedCount: 0 }, deletedCount > 0 ? [{ line, marker: changeMarkers.deleted }] : []],
    Delete: ({ line }, length) => [{ line, deletedCount: length }, []],
    Insert: ({ line, deletedCount }, length) => [{ line: line + length, deletedCount: 0 }, Array.makeBy(length, (index) => ({ line: line + index, marker: index < deletedCount ? changeMarkers.changed : changeMarkers.inserted }))],
};

const createChangeMarkers = (savedValue: string | undefined, doc: Text): RangeSet<LineMarker> => {
    const [{ deletedCount }, rows] = Array.mapAccum(TextDiff.lines(savedValue ?? doc.toString(), doc.toString()), { line: 1, deletedCount: 0 }, (counter, { _tag, items }) => countEdit[_tag](counter, items.length));
    const markers = [...rows.flat(), ...(deletedCount > 0 ? [{ line: doc.lines, marker: changeMarkers.deleted }] : [])];
    return RangeSet.of(
        markers.map(({ line, marker }) => marker.range(doc.line(Math.min(line, doc.lines)).from)),
        true,
    );
};

// --- [LANGUAGE] ------------------------------------------------------------------------

const measureIndent = (text: string, tabSize: number): number => countColumn(text, tabSize, Math.max(0, text.search(/\S/v)));

const findLastNonBlankLine = (doc: Text, line: number): number => (doc.line(line).text.trim() === '' ? findLastNonBlankLine(doc, line - 1) : line);

const findBlockEnd = ({ doc, tabSize }: EditorState, number: number): number => {
    const blockIndent = measureIndent(doc.line(number).text, tabSize);
    const next = Iterator.from(doc.iterLines(number + 1))
        .map((text, index) => ({ text, line: number + 1 + index }))
        .find(({ text }) => text.trim() !== '' && measureIndent(text, tabSize) <= blockIndent);
    return findLastNonBlankLine(doc, (next?.line ?? doc.lines + 1) - 1);
};

const indentationFolding = foldService.of((state, start, to) => {
    const { number, text } = state.doc.lineAt(start);
    const last = text.trim() === '' || number === state.doc.lines ? number : findBlockEnd(state, number);
    return last === number ? null : { from: to, to: state.doc.line(last).to };
});

const bracketIndentation = indentService.of((context, position) => {
    const { text, from } = context.lineAt(position, -1);
    return context.simulatedBreak === position ? context.lineIndent(from, -1) + (/[\(:\[\{]\s*$/v.test(text) ? context.unit : 0) : null;
});

const detectIndentUnit = (value: string): string =>
    Array.match(
        value
            .matchAll(/^(?<indentation>\t| {2,})\S/gmv)
            .map(({ groups }) => groups?.['indentation'] ?? '\t')
            .toArray(),
        { onEmpty: () => '\t', onNonEmpty: Array.min(Order.mapInput(Order.Number, (indentation: string) => indentation.length)) },
    );

const detectCommentTokens = Effect.fnUntraced(function* (language: string) {
    const { highlight } = yield* CodeHighlighter;
    const isComment = (text: string) => Effect.map(highlight(language, text), ([tokens = []]) => tokens.length > 0 && tokens.every(([, role]) => role === 'comment'));
    const line = yield* Effect.findFirst(lineComments, (mark) => isComment(`${mark} x`));
    const block = yield* Effect.findFirst(blockComments, ([open, close]) => isComment(`${open} x ${close}`));
    return { commentTokens: { ...Record.getSomes({ line }), ...Record.getSomes({ block: Option.map(block, ([open, close]) => ({ open, close })) }) } };
});

// --- [COMMANDS] ------------------------------------------------------------------------

const foldSelection: Command = ({ state, dispatch }) => {
    const { doc, selection } = state;
    const folds = CodeDocument.toRanges(foldedRanges(state));
    const targets = selection.ranges.map(({ from, to, empty }) => ({ from: doc.lineAt(from).to, to: doc.lineAt(empty ? to : to - 1).to })).filter(({ from, to }) => from < to);
    const isFolded = (span: { readonly from: number; readonly to: number }) => folds.some(({ from, to }) => from === span.from && to === span.to);
    const cursors = selection.ranges.map((range) =>
        Option.match(
            Array.findFirst(targets, ({ from, to }) => range.head > from && range.head <= to),
            { onNone: () => range, onSome: ({ from }) => EditorSelection.cursor(from) },
        ),
    );
    dispatch(state.update({ effects: targets.map((span) => (isFolded(span) ? unfoldEffect : foldEffect).of(span)), selection: EditorSelection.create(cursors, selection.mainIndex) }));
    return targets.length > 0;
};

const toggleInlineMark =
    (mark: string): Command =>
    ({ state, dispatch }) => {
        const size = mark.length;
        const change = state.changeByRange(({ from, to, anchor, head }) => {
            const isWrapped = state.sliceDoc(Math.max(0, from - size), from) === mark && state.sliceDoc(to, to + size) === mark;
            const offset = isWrapped ? -size : size;
            const removals = [
                { from: from - size, to: from },
                { from: to, to: to + size },
            ];
            const insertions = [
                { from, insert: mark },
                { from: to, insert: mark },
            ];
            return { changes: isWrapped ? removals : insertions, range: EditorSelection.range(anchor + offset, head + offset) };
        });
        dispatch(state.update(change, { userEvent: 'input', scrollIntoView: true }));
        return true;
    };

const markdownKeymap = keymap.of([
    { key: 'Mod-b', run: toggleInlineMark('**') },
    { key: 'Mod-i', run: toggleInlineMark('_') },
    { key: 'Mod-e', run: toggleInlineMark('`') },
]);

const findLinkAt = (state: EditorState, position: number): Option.Option<string> => {
    const { number, from } = state.doc.lineAt(position);
    const [, tokens] = Array.mapAccum(state.field(highlightedLines)?.lines[number - 1] ?? [], from, (start, [text, role]) => [start + text.length, { start, end: start + text.length, text, role }]);
    return Option.map(
        Array.findFirst(tokens, ({ start, end, role }) => role === 'link' && start <= position && position <= end),
        ({ text }) => text,
    );
};

// --- [VIEW] ----------------------------------------------------------------------------

const omitContent = Struct.omit<Props, readonly ['value', 'marks', 'savedValue', 'breakpoints', 'documentId', 'paneId', 'rows', 'language', 'name']>(['value', 'marks', 'savedValue', 'breakpoints', 'documentId', 'paneId', 'rows', 'language', 'name']);

const editorTheme = EditorView.theme({
    '&': { minBlockSize: 'calc(var(--rows, 1) * 1lh + var(--space-xs) * 2)', maxBlockSize: 'calc(var(--rows-maximum, infinity) * 1lh + var(--space-xs) * 2)' },
    '&.cm-focused': { outline: 'none' },
    '.cm-scroller': { font: 'inherit' },
    '.cm-content': { paddingBlock: 'var(--space-xs)' },
    '.cm-line': { paddingInline: 'var(--space-xs)' },
    '.cm-placeholder': { color: 'var(--color-muted)' },
    '.cm-gutters': { color: 'var(--color-secondary)', background: 'var(--code-background)', border: '0' },
    '.cm-lineNumbers .cm-gutterElement': { minInlineSize: '3ch', paddingInline: 'var(--space-2xs)', fontVariantNumeric: 'tabular-nums' },
    '.cm-foldGutter .cm-gutterElement': { minInlineSize: '1.5ch', cursor: 'pointer' },
    '.cm-fold': { display: 'inline-block', inlineSize: '0.4em', blockSize: '0.4em', marginBlockEnd: '0.2em', borderBlockEnd: '1.5px solid', borderInlineEnd: '1.5px solid', rotate: '45deg' },
    '.cm-folded': { rotate: '-45deg' },
    '.cm-changes .cm-gutterElement': { inlineSize: '3px' },
    '.cm-changes .cm-inserted': { background: 'var(--color-success-fill)' },
    '.cm-changes .cm-changed': { background: 'repeating-linear-gradient(var(--color-accent-fill) 0 4px, transparent 4px 6px)' },
    '.cm-changes .cm-deleted': { borderBlockStart: '3px solid var(--color-danger-fill)' },
    '.cm-breakpoints .cm-gutterElement': { display: 'grid', placeItems: 'center', minInlineSize: 'var(--target-minimum)', cursor: 'pointer' },
    '.cm-breakpoint::before': { inlineSize: '0', content: "''", border: '5px solid var(--color-danger-fill)', borderRadius: '50%' },
    '.cm-activeLine': { background: 'none' },
    '.cm-activeLineGutter': { color: 'var(--code-foreground)', background: 'none' },
    '&.cm-focused .cm-activeLine': { background: 'color-mix(in oklab, var(--color-neutral-tint) 50%, transparent)' },
    '.cm-cursor': { borderInlineStartColor: 'var(--code-foreground)' },
    '.cm-dropCursor': { borderInlineStartColor: 'var(--color-accent-fill)' },
    '.cm-selectionLayer .cm-selectionBackground': { background: 'var(--color-neutral-tint-pressed)' },
    '&.cm-focused > .cm-scroller > .cm-selectionLayer .cm-selectionBackground': { background: 'var(--color-accent-tint-pressed)' },
    '.cm-selectionMatch': { background: 'var(--color-neutral-tint-hover)' },
    '&.cm-focused .cm-matchingBracket': { background: 'var(--color-neutral-tint-hover)', outline: 'var(--border-width) solid var(--color-neutral-border)' },
    '&.cm-focused .cm-nonmatchingBracket': { background: 'var(--color-danger-tint)' },
    '.cm-foldPlaceholder': { color: 'var(--color-secondary)', background: 'var(--color-panel)', border: 'var(--border-width) solid var(--color-separator)' },
    '.cm-panels': { color: 'var(--color-neutral-text)', background: 'var(--color-panel)' },
    '.cm-panel.cm-search': { paddingBlock: 'var(--space-2xs)', paddingInline: 'var(--space-xs)', fontFamily: 'var(--font-body)' },
    '.cm-textfield, .cm-button': { minBlockSize: 'var(--control-size)', font: 'inherit', color: 'inherit', background: 'var(--color-canvas)', border: 'var(--border-width) solid var(--color-neutral-border)', borderRadius: 'var(--radius-control)' },
    '.cm-searchMatch': { background: 'var(--color-warning-tint-hover)' },
    '.cm-searchMatch-selected': { background: 'var(--color-warning-tint-pressed)', outline: 'var(--border-width) solid var(--color-warning-border)' },
    '@media (forced-colors: active)': { '.cm-selectionLayer .cm-selectionBackground': { forcedColorAdjust: 'none', background: 'color-mix(in srgb, Highlight 35%, Canvas)' }, '.cm-changes .cm-inserted, .cm-changes .cm-changed': { borderInlineStart: '3px solid' } },
});

const configure = (props: Props, emit: (event: Event) => boolean): Extension => {
    const { label, description, content = 'code', lineNumbers: hasLineNumbers = content === 'code', lineWrapping = content === 'prose', tabKey = content === 'code' ? 'indent' : 'moveFocus', placeholder: placeholderText, disabled = false, invalid = false, locale } = props;
    const { locale: _, ...words } = phrases(locale);
    const unit =
        props.indentUnit === undefined
            ? detectIndentUnit(props.value)
            : Match.value(props.indentUnit).pipe(
                  Match.when('tab', () => '\t'),
                  Match.orElse((width) => ' '.repeat(width)),
              );
    const descriptionText = [description, tabKey === 'indent' ? words['Tab indents'] : undefined].filter((text) => text !== undefined).join(' ');
    const toggleBreakpointAt = ({ state, dispatch }: EditorView, position: number) => {
        const { number } = state.doc.lineAt(position);
        dispatch({ effects: updateBreakpoints.of((lines) => (lines.includes(number) ? lines.filter((line) => line !== number) : [...lines, number])) });
        return true;
    };
    const openLinkAt = (state: EditorState, position: number) => Option.exists(findLinkAt(state, position), (url) => emit(EditorProps.Event.LinkOpened({ url })));
    const releaseTab: Command = ({ state, dispatch }) => {
        dispatch({ effects: setTabReleased.of(true) });
        return !state.field(tabReleased);
    };
    const unlessTabReleased =
        (command: Command): Command =>
        (view) =>
            !view.state.field(tabReleased) && command(view);
    return [
        EditorState.readOnly.of(disabled),
        EditorView.editable.of(!disabled),
        EditorState.phrases.of(words),
        props.breakpoints === undefined
            ? []
            : [gutter({ class: 'cm-breakpoints', renderEmptyElements: true, markers: ({ state }) => state.field(breakpointField), domEventHandlers: { mousedown: (view, { from }) => toggleBreakpointAt(view, from) } }), keymap.of([{ key: 'F9', run: (view) => toggleBreakpointAt(view, view.state.selection.main.head) }])],
        hasLineNumbers
            ? [
                  lineNumbers(),
                  foldGutter({ foldingChanged: ({ startState, state }) => startState.facet(foldService) !== state.facet(foldService), markerDOM: (isOpen) => Object.assign(document.createElement('span'), { className: isOpen ? 'cm-fold' : 'cm-fold cm-folded', title: words[isOpen ? 'Fold line' : 'Unfold line'] }) }),
                  highlightActiveLineGutter(),
              ]
            : [],
        props.savedValue === undefined ? [] : gutter({ class: 'cm-changes', markers: ({ state }) => state.field(changeMarkerField) }),
        indentUnit.of(unit),
        lineWrapping ? EditorView.lineWrapping : [],
        placeholderText === undefined ? [] : placeholder(placeholderText),
        tabKey === 'indent'
            ? keymap.of([
                  { key: 'Tab', run: unlessTabReleased((view) => (view.state.selection.ranges.some(({ empty }) => !empty) ? indentMore : insertTab)(view)), shift: unlessTabReleased(indentLess) },
                  { key: 'Escape', run: releaseTab },
              ])
            : [],
        keymap.of([{ key: 'Alt-Enter', run: ({ state }) => openLinkAt(state, state.selection.main.head) }]),
        EditorView.domEventHandlers({ mousedown: ({ metaKey, ctrlKey, clientX, clientY }, view) => (metaKey || ctrlKey) && openLinkAt(view.state, view.posAtCoords({ x: clientX, y: clientY }, false)) }),
        content === 'prose'
            ? [EditorView.perLineTextDirection.of(true), EditorView.contentAttributes.of({ dir: 'auto', spellcheck: 'true', autocorrect: 'on', autocapitalize: 'sentences' })]
            : [EditorView.contentAttributes.of({ dir: 'ltr', translate: 'no', spellcheck: 'false', autocorrect: 'off', autocapitalize: 'off', writingsuggestions: 'false' }), highlightActiveLine()],
        EditorView.contentAttributes.of({ 'aria-label': label, ...(invalid && { 'aria-invalid': 'true' }), ...(descriptionText !== '' && { 'aria-description': descriptionText }) }),
    ];
};

const base: Extension = [
    highlightedLines,
    markField,
    changeMarkerField,
    breakpointField,
    tabReleased,
    EditorView.focusChangeEffect.of((_, focusing) => (focusing ? null : setTabReleased.of(false))),
    highlightPlugin,
    editorTheme,
    highlightSpecialChars(),
    drawSelection(),
    dropCursor(),
    rectangularSelection(),
    crosshairCursor(),
    codeFolding(),
    bracketMatching(),
    closeBrackets(),
    highlightSelectionMatches(),
    search({ top: true }),
    keymap.of([...closeBracketsKeymap, { key: 'Ctrl-Shift-[', mac: 'Cmd-Alt-[', run: foldSelection }, ...foldKeymap, ...searchKeymap, ...defaultKeymap]),
];

const createEvents = ({ state, startState, selectionSet, focusChanged, view: { hasFocus } }: ViewUpdate, document: CodeDocument): readonly Event[] => {
    const { main, ranges } = state.selection;
    const line = state.doc.lineAt(main.head);
    const spans = ranges.map(({ from, to }) => ({ start: document.offset(state.doc, from), end: document.offset(state.doc, to) }));
    const breakpoints = getBreakpointLines(state);
    return [
        ...(selectionSet && Array.isReadonlyArrayNonEmpty(spans) ? [EditorProps.Event.SelectionChanged({ selection: { ranges: spans, line: line.number, column: main.head - line.from + 1 } })] : []),
        ...(focusChanged ? [EditorProps.Event.FocusChanged({ focused: hasFocus })] : []),
        ...(Equal.equals(getBreakpointLines(startState), breakpoints) ? [] : [EditorProps.Event.BreakpointsChanged({ breakpoints })]),
    ];
};

const createEffects = (state: EditorState, props: Props, last: Props | undefined, reconfigure: (props: Props) => StateEffect<unknown>): readonly StateEffect<unknown>[] => {
    const rows = CodeLine.groupMarks(props.value, props.marks ?? []);
    const activeIndex = rows.findIndex((lineMarks) => lineMarks.some(({ kind }) => kind === 'activeMatch'));
    const activeMark = rows[activeIndex]?.find(({ kind }) => kind === 'activeMatch');
    const hasSameMarks = last !== undefined && Equal.equals(props.marks, last.marks);
    return [
        ...(last === undefined || Equal.equals(omitContent(props), omitContent(last)) ? [] : [reconfigure(props)]),
        ...(hasSameMarks ? [] : [setMarks.of(rows)]),
        ...(Equal.equals(props.breakpoints ?? [], getBreakpointLines(state)) ? [] : [updateBreakpoints.of(() => props.breakpoints ?? [])]),
        ...(hasSameMarks || activeMark === undefined || activeIndex >= state.doc.lines ? [] : [EditorView.scrollIntoView(state.doc.line(activeIndex + 1).from + activeMark.start, { y: 'center' })]),
    ];
};

const CodePane = (
    node: HTMLElement,
    initial: Props,
    changes: Stream.Stream<Props>,
    {
        documents,
        languages = {},
        extensions = () => [],
        history,
    }: {
        readonly documents: Map<string, CodeDocument>;
        readonly languages?: Record.ReadonlyRecord<string, () => Promise<Extension>> | undefined;
        readonly extensions?: ((opened: { readonly language: string | undefined; readonly paneId: string }) => Extension) | undefined;
        readonly history?: ConstructorParameters<typeof CodeDocument>[1];
    },
): Stream.Stream<Event, never, CodeHighlighter> =>
    Stream.callback<Event, never, CodeHighlighter>(
        Effect.fnUntraced(function* (events) {
            const { highlight } = yield* CodeHighlighter;
            const documentTexts = yield* Queue.sliding<Text>(1);
            const emit = (event: Event) => Queue.offerUnsafe(events, event);
            const { value, documentId, paneId = '', language: initialLanguage } = initial;
            const document = Option.fromUndefinedOr(documentId).pipe(
                Option.flatMap((id) => Option.fromUndefinedOr(documents.get(id))),
                Option.getOrElse(() => new CodeDocument(value, history)),
            );
            Option.map(Option.fromUndefinedOr(documentId), (id) => documents.set(id, document));
            const field = node.querySelector<HTMLTextAreaElement>('textarea:focus');
            const settings = new Compartment();
            const languageSupport = new Compartment();
            const nonceExtensions = Array.fromNullishOr(node.ownerDocument.querySelector<HTMLElement>("meta[property='csp-nonce']")).map(({ nonce }) => EditorView.cspNonce.of(nonce));
            const view = yield* document.attach(paneId, node.querySelector<HTMLElement>("[part~='CodeEditor-host']") ?? node, (text) => emit(EditorProps.Event.Updated({ value: text })), [
                keymap.of([{ key: 'Mod-Enter', run: () => emit(EditorProps.Event.Submitted()) }]),
                nonceExtensions,
                extensions({ language: initialLanguage, paneId }),
                settings.of(configure(initial, emit)),
                languageSupport.of([]),
                base,
                EditorView.updateListener.of((update) => {
                    Queue.offerUnsafe(documentTexts, update.state.doc);
                    Queue.offerAllUnsafe(events, createEvents(update, document));
                }),
            ]);
            const update = (last: Props | undefined, props: Props): Props => {
                document.write(props.value);
                view.dispatch({ effects: createEffects(view.state, props, last, (next) => settings.reconfigure(configure(next, emit))) });
                return props;
            };
            const applyIfCurrent = (doc: Text, effect: StateEffect<unknown>) => Effect.sync(() => view.dispatch({ effects: view.state.doc === doc ? effect : [] }));
            update(undefined, initial);
            Array.fromNullishOr(field).forEach(({ selectionStart, selectionEnd }) => {
                view.focus();
                view.dispatch({ selection: EditorSelection.single(selectionStart, selectionEnd) });
            });
            emit(EditorProps.Event.Mounted());
            yield* Effect.forkScoped(Stream.runFold(changes, () => initial, update));
            const allProps = Stream.concat(Stream.succeed(initial), changes);
            const highlightRequests = allProps.pipe(
                Stream.map(({ language = '', savedValue }) => ({ language, savedValue })),
                Stream.changes,
                Stream.zipLatest(Stream.changesWith(Stream.fromQueue(documentTexts), (one, other) => one === other)),
            );
            yield* highlightRequests.pipe(
                Stream.runForEach(([{ language, savedValue }, doc]) =>
                    applyIfCurrent(doc, setChangeMarkers.of(createChangeMarkers(savedValue, doc))).pipe(
                        Effect.andThen(highlight(language, doc.toString())),
                        Effect.flatMap((lines) => applyIfCurrent(doc, setHighlightedLines.of({ doc, lines }))),
                        Effect.tapError(Effect.logWarning),
                        Effect.ignore,
                    ),
                ),
                Effect.forkScoped,
            );
            const loadLanguageSupport = (language: string): Effect.Effect<Extension, UiError, CodeHighlighter> =>
                Option.match(Record.get(languages, language), {
                    onNone: () => Effect.map(detectCommentTokens(language), (data) => [indentationFolding, bracketIndentation, EditorState.languageData.of(() => [data])]),
                    onSome: (load) => Effect.tryPromise({ try: load, catch: UiError.from({ _tag: 'Missing' }, language) }),
                });
            yield* allProps.pipe(
                Stream.map(({ language = '' }) => language),
                Stream.changes,
                Stream.runForEach((language) =>
                    loadLanguageSupport(language).pipe(
                        Effect.map((extension) => view.dispatch({ effects: languageSupport.reconfigure([extension, language === 'markdown' ? markdownKeymap : []]) })),
                        Effect.tapError(Effect.logWarning),
                        Effect.ignore,
                    ),
                ),
                Effect.forkScoped,
            );
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { CodePane };
