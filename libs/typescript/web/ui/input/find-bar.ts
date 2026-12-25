import { translate } from '@rasm/intl/translate';
import { isForeground } from '@rasm/web-interaction/focus/is-foreground';
import { KeyScope } from '@rasm/web-interaction/keyboard/scope';
import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { Array, Effect, Function, MutableRef, Number, Option, Predicate, Queue, Record, Result, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Command, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { Button, Input } from 'effect/ui/kit';
import { CaseSensitive, ChevronDown, ChevronRight, ChevronUp, Languages, Regex, Repeat, TextSelect, WholeWord, X } from 'lucide';
import { decorate } from '#/decorate';
import { Icon } from '#/display/icon';
import { InputField } from '#/input/field';
import { FindQuery } from '#/input/find-query';
import { LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const icons: Record.ReadonlyRecord<typeof FindQuery.Option.Type, typeof X> = { caseSensitive: CaseSensitive, wholeWord: WholeWord, regularExpression: Regex, matchDiacritics: Languages, wrapAround: Repeat, inSelection: TextSelect };

const texts = translate(
    'en',
    {
        find: 'Find',
        replace: 'Replace',
        showReplace: 'Show replace',
        replaceWith: 'Replace with',
        replaceAll: 'Replace all',
        previous: 'Previous match',
        next: 'Next match',
        searching: 'Searching…',
        caseSensitive: 'Match case',
        wholeWord: 'Whole word',
        regularExpression: 'Regular expression',
        matchDiacritics: 'Match diacritics',
        wrapAround: 'Wrap around',
        inSelection: 'Find in selection',
    },
    {
        ar: {
            find: 'بحث',
            replace: 'استبدال',
            showReplace: 'إظهار الاستبدال',
            replaceWith: 'استبدال بـ',
            replaceAll: 'استبدال الكل',
            previous: 'التطابق السابق',
            next: 'التطابق التالي',
            searching: 'جارٍ البحث…',
            caseSensitive: 'مطابقة حالة الأحرف',
            wholeWord: 'كلمة كاملة',
            regularExpression: 'تعبير نمطي',
            matchDiacritics: 'مطابقة التشكيل',
            wrapAround: 'المتابعة من البداية',
            inSelection: 'البحث في التحديد',
        },
        fa: {
            find: 'یافتن',
            replace: 'جایگزینی',
            showReplace: 'نمایش جایگزینی',
            replaceWith: 'جایگزین با',
            replaceAll: 'جایگزینی همه',
            previous: 'مورد قبلی',
            next: 'مورد بعدی',
            searching: 'در حال جست‌وجو…',
            caseSensitive: 'تطبیق بزرگی و کوچکی حروف',
            wholeWord: 'واژهٔ کامل',
            regularExpression: 'عبارت باقاعده',
            matchDiacritics: 'تطبیق اعراب',
            wrapAround: 'ادامه از آغاز',
            inSelection: 'یافتن در انتخاب',
        },
    },
);

// --- [TYPES] ---------------------------------------------------------------------------

const MatchCount = Schema.Struct({ count: Schema.Natural, activeIndex: Schema.NullOr(Schema.Natural), isSearching: Schema.optional(Schema.Boolean) });

// --- [HIGHLIGHT] -----------------------------------------------------------------------

const findBlock = (element: Element): Element => {
    const { parentElement } = element;
    return parentElement !== null && /^(?:contents|inline)/v.test(getComputedStyle(element).display) ? findBlock(parentElement) : element;
};

const readText = (root: Element) => {
    const walker = root.ownerDocument.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    const nodes = Array.unfold(undefined, () => Option.map(Option.fromNullOr(walker.nextNode()), (node) => [node, undefined] as const));
    const visibleNodes = nodes.flatMap((node) => Array.fromNullishOr(node.parentElement).flatMap((element) => (element.checkVisibility({ visibilityProperty: true }) ? [{ node, block: findBlock(element) }] : [])));
    const [{ text }, textNodes] = Array.mapAccum(visibleNodes, { text: '', block: root }, (previous, { node, block }) => {
        const precedingText = previous.text === '' || block === previous.block ? previous.text : `${previous.text}\n`;
        return [
            { text: `${precedingText}${node.textContent ?? ''}`, block },
            { node, offset: precedingText.length },
        ] as const;
    });
    return { text, textNodes };
};

const createRange = (textNodes: ReturnType<typeof readText>['textNodes'], { start, end }: typeof FindQuery.Span.Type) => {
    const locate = (offset: number) =>
        Option.map(
            Array.findLast(textNodes, (textNode) => textNode.offset <= offset),
            (textNode) => [textNode.node, Number.min(offset - textNode.offset, textNode.node.textContent?.length ?? 0)] as const,
        );
    return Option.map(Option.all([locate(start), locate(Number.max(start, end - 1))]), ([startPoint, [endNode, endOffset]]) => {
        const range = new Range();
        range.setStart(...startPoint);
        range.setEnd(endNode, endOffset + Number.min(1, end - start));
        return range;
    });
};

const measureOverflow = (start: number, end: number, frameStart: number, frameEnd: number) => (start < frameStart || end > frameEnd ? (start + end - frameStart - frameEnd) / 2 : 0);

const scrollToRange = (range: Range): void =>
    Array.unfold(range.startContainer.parentElement, (element) => (element === null ? Option.none() : Option.some([element, element.parentElement] as const))).forEach((container) => {
        const { top, bottom, left, right } = range.getBoundingClientRect();
        const frame = container === container.ownerDocument.scrollingElement ? new DOMRect(0, 0, innerWidth, innerHeight) : container.getBoundingClientRect();
        container.scrollBy({ top: measureOverflow(top, bottom, frame.top, frame.bottom), left: measureOverflow(left, right, frame.left, frame.right) });
    });

const updateHighlight = (name: string, previousRanges: readonly Range[], ranges: readonly Range[]) => {
    const highlight = UndefinedOr.match(CSS.highlights.get(name), { onUndefined: () => new Highlight(), onDefined: Function.identity });
    previousRanges.forEach((range) => {
        highlight.delete(range);
    });
    ranges.forEach((range) => {
        highlight.add(range);
    });
    CSS.highlights.set(name, highlight);
};

const MatchHighlight = Mount.makeStream('FindBar.Highlight', { args: { query: FindQuery, selection: Schema.optional(Schema.Array(FindQuery.Span)) } }, (node: HTMLElement, initialArgs, changes) =>
    Stream.unwrap(
        Effect.gen(function* () {
            const args = MutableRef.make(initialArgs);
            const highlightedRanges = MutableRef.make<{ readonly matches: readonly Range[]; readonly active: readonly Range[] }>({ matches: [], active: [] });
            const highlight = (ranges: { readonly matches: readonly Range[]; readonly active: readonly Range[] }) => {
                const previousRanges = MutableRef.getAndSet(highlightedRanges, ranges);
                updateHighlight('find', previousRanges.matches, ranges.matches);
                updateHighlight('find-active', previousRanges.active, ranges.active);
                return previousRanges;
            };
            const refresh = Effect.sync(() => {
                const { query, selection } = MutableRef.get(args);
                const { text, textNodes } = readText(node);
                const { spans, activeIndex } = Result.getOrElse(query.search(text, selection), () => new FindQuery.Result({ matches: [], ranges: [], activeIndex: null }));
                const ranges = spans.map((span) => createRange(textNodes, span));
                const active = activeIndex === null ? [] : Array.fromNullishOr(ranges[activeIndex]).flatMap(Option.toArray);
                const previousRanges = highlight({ matches: ranges.flatMap(Option.toArray), active });
                active.filter((range) => !previousRanges.active.some((previousRange) => previousRange.compareBoundaryPoints(Range.START_TO_START, range) === 0)).forEach(scrollToRange);
                return { text };
            });
            yield* Effect.addFinalizer(() => Effect.sync(() => highlight({ matches: [], active: [] })));
            const mutations = Stream.callback<void>((queue) =>
                Effect.acquireRelease(
                    Effect.sync(() => {
                        const observer = new MutationObserver(() => {
                            Queue.offerUnsafe(queue, undefined);
                        });
                        observer.observe(node, { subtree: true, childList: true, characterData: true });
                        return observer;
                    }),
                    (observer) => Effect.sync(() => observer.disconnect()),
                ),
            );
            const argChanges = Stream.map(changes, (next) => {
                MutableRef.set(args, next);
            });
            return Stream.merge(argChanges, mutations).pipe(
                Stream.mapEffect(() => refresh),
                Stream.changesWith((previous, next) => previous.text === next.text),
            );
        }),
    ),
);

// --- [COMPONENT] -----------------------------------------------------------------------

const PatternInput = Html.ref('FindBarPattern', 'input');

const Direction = Schema.Literals([1, -1]);

const Events = UiSchema.TaggedEnum({ Updated: { query: FindQuery }, Stepped: { direction: Direction }, Replaced: { text: Schema.String, count: Schema.Natural, selection: Schema.Array(FindQuery.Span) }, Closed: {} });

const Message = UiSchema.TaggedEnum({
    ChangedText: { field: Schema.Literals(['pattern', 'replacement']), value: Schema.String },
    ToggledOption: { option: FindQuery.Option },
    Stepped: { direction: Direction },
    RequestedReplace: { scope: Schema.Literals(['active', 'all']) },
    ToggledReplace: {},
    Closed: {},
    RequestedFocus: {},
});

const shortcuts = { next: { hotkey: 'Mod+G', options: { requireReset: false } }, previous: { hotkey: 'Mod+Shift+G', options: { requireReset: false } }, find: { hotkey: 'Mod+F' } } as const;

const FindShortcuts = Mount.makeStream('FindBar.Shortcuts', {}, (node: HTMLElement) =>
    Stream.unwrap(
        Effect.map(Effect.yieldNow, () => {
            const scope = KeyScope.of(node);
            const scopedShortcuts = Record.map(shortcuts, (shortcut) => ({ ...shortcut, scope }));
            return Stream.map(Shortcuts.stream(scopedShortcuts, { accepts: () => isForeground(node) }), ({ id }) => ({ next: Message.Stepped({ direction: 1 }), previous: Message.Stepped({ direction: -1 }), find: Message.RequestedFocus() })[id]);
        }),
    ),
);

const focusCommands = [Command.asNoop(HtmlCommand.Focus.make({ ref: PatternInput })), Command.asNoop(HtmlCommand.Select.make({ ref: PatternInput }))] as const;

const Bar = Html.component({
    name: 'FindBar',
    props: Schema.Struct({ query: FindQuery, source: Schema.Union([Schema.String, MatchCount]), selection: Schema.optional(Schema.Array(FindQuery.Span)), options: Schema.Array(FindQuery.Option), label: Schema.optional(Schema.String), isReplaceable: Schema.Boolean, isClosable: Schema.Boolean }),
    model: Schema.Struct({ isReplaceOpen: Schema.Boolean }),
    message: Message,
    events: Events,
    reads: { locale: { provider: LocaleProvider, optional: true } },
    restore: false,
}).make({
    init: ($) => $.set({ isReplaceOpen: true }).run(...focusCommands),
    update: ($, message) => {
        const { query, source, selection } = $.props;
        const emitQuery = (next: FindQuery) => $.emit(Events.Updated({ query: next }));
        return Message.match(message, {
            ChangedText: ({ field, value }) => emitQuery(query.update({ [field]: value })),
            ToggledOption: ({ option }) => emitQuery(query.update({ options: query.has(option) ? query.options.filter((enabledOption) => enabledOption !== option) : [...query.options, option] })),
            Stepped: ({ direction }) => (Predicate.isString(source) ? Result.match(query.search(source, selection), { onFailure: () => $.model, onSuccess: (result) => emitQuery(query.step(result, direction)) }) : $.emit(Events.Stepped({ direction }))),
            RequestedReplace: ({ scope }) => Option.match(Predicate.isString(source) ? query.replace(source, scope, selection) : Option.none(), { onNone: () => $.model, onSome: ({ query: next, ...edit }) => $.emit(Events.Replaced(edit), Events.Updated({ query: next })) }),
            ToggledReplace: () => $.evolve({ isReplaceOpen: !$.model.isReplaceOpen }),
            Closed: () => $.emit(Events.Closed()),
            RequestedFocus: () => $.run(...focusCommands),
        });
    },
    view: (h, { isReplaceOpen }) => {
        const { query, source, selection, options, isReplaceable, isClosable, label } = h.props;
        const { locale } = h.reads;
        const labels = { ...LocaleProvider.text(locale), ...texts(locale) };
        const result = Predicate.isString(source) ? Result.map(query.search(source, selection), ({ matches, activeIndex }): typeof MatchCount.Type => ({ count: matches.length, activeIndex })) : Result.succeed(source);
        const { count, activeIndex, isSearching = false } = Result.getOrElse(result, (): typeof MatchCount.Type => ({ count: 0, activeIndex: null }));
        const positionText = activeIndex === null ? labels.results(count) : labels.position({ position: activeIndex + 1, count });
        const countText = count === 0 ? labels.noResults : positionText;
        const statusText = isSearching ? labels.searching : countText;
        const button = (name: string, message: typeof Message.Type, { icon, disabled = false, pressed }: { readonly icon?: typeof X; readonly disabled?: boolean; readonly pressed?: boolean }) =>
            Button(h, {
                element: decorate(h.button.key(name), 'button', { size: 'xs', variant: 'ghost', shape: icon === undefined ? undefined : 'square' })
                    .attrs({ 'aria-label': icon === undefined ? undefined : name, title: icon === undefined ? undefined : name, ...(pressed !== undefined && { 'aria-pressed': `${pressed}`, 'data-pressed': pressed ? '' : undefined }) })
                    .children(icon === undefined ? name : Icon(h, icon)),
                props: { disabled, focusableWhenDisabled: true },
                onPress: message,
            });
        const textField = (name: 'pattern' | 'replacement', fieldLabel: string, keyMessages: (isShiftPressed: boolean) => Record.ReadonlyRecord<string, typeof Message.Type | undefined>) =>
            InputField(h, { key: name, label: fieldLabel, labelHidden: true, labelElement: 'label', hasFrame: true, filled: query[name] !== '', errors: name === 'pattern' ? Array.fromOption(Result.getFailure(result)) : [] }, ({ control }) => {
                const input = control(h.input).attrs({ type: 'text', enterkeyhint: name === 'pattern' ? 'search' : undefined, placeholder: fieldLabel, autocomplete: 'off', autocapitalize: 'none', autocorrect: 'off', spellcheck: 'false', dir: query[name] === '' ? undefined : 'auto' });
                return Input(h, { element: name === 'pattern' ? input.ref(PatternInput) : input, props: { value: query[name] }, onUpdate: ({ value }) => Message.ChangedText({ field: name, value }) }).on('keydown', ({ key, shift, composing }) => (composing ? undefined : keyMessages(shift)[key]), {
                    preventDefault: true,
                });
            });
        const closeMessage = isClosable ? Message.Closed() : undefined;
        const escapeMessage = query.pattern === '' ? closeMessage : Message.ChangedText({ field: 'pattern', value: '' });
        return h.search
            .attrs({ part: 'FindBar', 'aria-label': label ?? labels.find })
            .onMount(FindShortcuts())
            .children(
                h.div
                    .key('find')
                    .attr('part', 'FindBar-row')
                    .children(
                        isReplaceable ? button(labels.showReplace, Message.ToggledReplace(), { icon: isReplaceOpen ? ChevronDown : ChevronRight }).attrs({ 'aria-expanded': `${isReplaceOpen}` }) : undefined,
                        textField('pattern', labels.find, (isShiftPressed) => ({ Enter: Message.Stepped({ direction: isShiftPressed ? -1 : 1 }), Escape: escapeMessage })),
                        h.output
                            .key('status')
                            .attrs({ part: 'FindBar-status', 'aria-busy': isSearching ? 'true' : undefined })
                            .children(query.pattern === '' || Result.isFailure(result) ? '' : statusText),
                        options.map((option) => button(labels[option], Message.ToggledOption({ option }), { icon: icons[option], pressed: query.has(option) })),
                        button(labels.previous, Message.Stepped({ direction: -1 }), { icon: ChevronUp, disabled: count === 0 }),
                        button(labels.next, Message.Stepped({ direction: 1 }), { icon: ChevronDown, disabled: count === 0 }),
                        closeMessage === undefined ? undefined : button(labels.close, closeMessage, { icon: X }),
                    ),
                isReplaceable && isReplaceOpen
                    ? h.div
                          .key('replace')
                          .attr('part', 'FindBar-row')
                          .children(
                              textField('replacement', labels.replaceWith, () => ({ Enter: Message.RequestedReplace({ scope: 'active' }), Escape: closeMessage })),
                              button(labels.replace, Message.RequestedReplace({ scope: 'active' }), { disabled: activeIndex === null }),
                              button(labels.replaceAll, Message.RequestedReplace({ scope: 'all' }), { disabled: count === 0 }),
                          )
                    : undefined,
            );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

type FindBar<Msg> = { readonly key?: string | undefined; readonly label?: string | undefined; readonly query: FindQuery; readonly onUpdate: (query: FindQuery) => Msg; readonly onClose?: Msg | undefined } & (
    | {
          readonly source: string;
          readonly selection?: readonly (typeof FindQuery.Span.Type)[] | undefined;
          readonly options?: readonly Exclude<typeof FindQuery.Option.Type, 'matchDiacritics'>[] | undefined;
          readonly onReplace?: ((edit: { readonly text: string; readonly count: number; readonly selection: readonly (typeof FindQuery.Span.Type)[] }) => Msg) | undefined;
          readonly onStep?: undefined;
      }
    | { readonly source: typeof MatchCount.Type; readonly options?: readonly (typeof FindQuery.Option.Type)[] | undefined; readonly onStep: (direction: typeof Direction.Type) => Msg; readonly selection?: undefined; readonly onReplace?: undefined }
);

const listOptions = <Msg>({ source, selection, options }: FindBar<Msg>): readonly (typeof FindQuery.Option.Type)[] => options ?? (Predicate.isString(source) ? ['caseSensitive', 'wholeWord', 'regularExpression', 'wrapAround', ...(selection === undefined ? [] : ['inSelection' as const])] : []);

const FindBar = Object.assign(
    <Msg>(h: Html.H<Msg>, options: FindBar<Msg>) => {
        const { key, onUpdate, onStep, onReplace, onClose } = options;
        return Bar(h, {
            ...(key !== undefined && { key }),
            props: { ...Struct.pick(options, ['query', 'source', 'selection', 'label']), options: listOptions(options), isReplaceable: onReplace !== undefined, isClosable: onClose !== undefined },
            onEmit: { Updated: ({ query }) => onUpdate(query), Stepped: ({ direction }) => onStep?.(direction), Replaced: ({ text, count, selection }) => onReplace?.({ text, count, selection }), Closed: () => onClose },
        });
    },
    { Highlight: MatchHighlight },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FindBar };
