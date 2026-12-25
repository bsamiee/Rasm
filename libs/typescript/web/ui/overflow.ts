import { Array, Effect, Equal, Match, MutableRef, Number, Option, Order, Queue, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';

// --- [VALUES] --------------------------------------------------------------------------

const sizeProperty = '--overflow-size';

// --- [TYPES] ---------------------------------------------------------------------------

const Row = Schema.Struct({ keep: Schema.optionalKey(Schema.Literals(['first', 'last', 'both'])) });

const Layouts = Schema.Struct({ layouts: Schema.NonEmptyArray(Schema.String), axis: Schema.optionalKey(Schema.Literals(['inline', 'block', 'both'])) });

const Lines = Schema.Struct({ lines: Schema.Literals(['balanced', 'equal']) });

const Options = Schema.Union([Layouts, Lines, Row]);

const Message = UiSchema.TaggedEnum({ Fitted: { visibleCount: Schema.Int }, Arranged: { layout: Schema.String } });

type RowSizes = { readonly sizes: readonly number[]; readonly gap: number; readonly availableSize: number };

// --- [OPERATIONS] ----------------------------------------------------------------------

const sumSizes = (sizes: readonly number[], gap: number) => Number.sumAll(sizes) + gap * Math.max(0, sizes.length - 1);

const priorities = { first: (count: number) => Array.makeBy(count, (index) => index), last: (count: number) => Array.makeBy(count, (index) => count - 1 - index), both: (count: number) => [0, ...Array.makeBy(Math.max(0, count - 1), (index) => count - 1 - index)] } as const;

const findVisibleIndexes = ({ sizes, gap, availableSize }: RowSizes, menuSize: number, keep: NonNullable<(typeof Row.Type)['keep']>): ReadonlySet<number> => {
    const priority = priorities[keep](sizes.length).slice(0, sizes.length);
    const cumulativeSizes = Array.scan(priority, menuSize === 0 ? -gap : menuSize, (size, index) => size + gap + (sizes[index] ?? 0));
    return new Set(sumSizes(sizes, gap) <= availableSize ? priority : priority.filter((_, position) => (cumulativeSizes[position + 1] ?? 0) <= availableSize));
};

const countLines = ({ sizes, gap }: RowSizes, width: number) => Array.reduce(sizes, { lines: 0, remaining: 0 }, ({ lines, remaining }, size) => (lines > 0 && size + gap <= remaining ? { lines, remaining: remaining - size - gap } : { lines: lines + 1, remaining: width - size })).lines;

const findNarrowestWidth = (row: RowSizes) => {
    const lines = countLines(row, row.availableSize);
    const lineWidths = row.sizes.flatMap((_, start) => row.sizes.slice(start).map((_last, count) => sumSizes(row.sizes.slice(start, start + count + 1), row.gap)));
    return Array.match(
        lineWidths.filter((width) => width <= row.availableSize && countLines(row, width) === lines),
        { onEmpty: () => row.availableSize, onNonEmpty: Array.min(Order.Number) },
    );
};

const widths = new WeakMap<Element, number>();

const measureWidth = (child: Element) => {
    const width = child.matches('[data-overflow-hidden]') ? (widths.get(child) ?? 0) : child.getBoundingClientRect().width;
    widths.set(child, width);
    return width;
};

const parsePixels = (length: string) => Option.getOrElse(Number.parse(length.replace('px', '')), () => 0);

const measureRow = (node: HTMLElement, children: readonly Element[]): RowSizes => {
    const { columnGap, paddingInlineStart, paddingInlineEnd } = getComputedStyle(node);
    return { sizes: children.map(measureWidth), gap: parsePixels(columnGap), availableSize: node.clientWidth - parsePixels(paddingInlineStart) - parsePixels(paddingInlineEnd) };
};

const setHidden = (element: Element, isHidden: boolean) => element.toggleAttribute('data-overflow-hidden', isHidden);

const applyOptions = (node: HTMLElement) =>
    Match.type<typeof Options.Type>().pipe(
        Match.when({ layouts: Match.defined }, ({ layouts, axis = 'inline' }) => {
            const isFitting = (layout: string) => {
                Object.assign(node.dataset, { layout });
                return (axis === 'block' || node.scrollWidth <= node.clientWidth) && (axis === 'inline' || node.scrollHeight <= node.clientHeight);
            };
            const layout = layouts.find(isFitting) ?? Array.lastNonEmpty(layouts);
            return Message.Arranged({ layout });
        }),
        Match.when({ lines: Match.defined }, ({ lines }) => {
            Object.assign(node.dataset, { overflowLines: lines });
            node.style.removeProperty(sizeProperty);
            const row = measureRow(node, [...node.children]);
            node.style.setProperty(sizeProperty, `${Math.ceil(lines === 'equal' ? Array.reduce(row.sizes, 0, Number.max) : findNarrowestWidth(row))}px`);
            return Message.Fitted({ visibleCount: row.sizes.length });
        }),
        Match.orElse(({ keep = 'first' }) => {
            const menuTriggers = [...node.children].filter((child) => child.matches('[data-overflow-more]'));
            const children = [...node.children].filter((child) => !menuTriggers.includes(child));
            const visible = findVisibleIndexes(measureRow(node, children), Number.sumAll(menuTriggers.map(measureWidth)), keep);
            children.forEach((child, index) => {
                setHidden(child, !visible.has(index));
            });
            menuTriggers.forEach((child) => {
                setHidden(child, visible.size === children.length);
            });
            return Message.Fitted({ visibleCount: visible.size });
        }),
    );

const OverflowMount = Mount.makeStream('Overflow', { args: { options: Options } }, (node: HTMLElement, { options }) =>
    Stream.callback<typeof Message.Type>((queue) =>
        Effect.acquireRelease(
            Effect.sync(() => {
                const apply = applyOptions(node);
                const frame = MutableRef.make(0);
                const watched = () => [node, ...Array.fromNullishOr(node.parentElement), ...node.children];
                const measure = () =>
                    watched()
                        .map((element) => element.getBoundingClientRect())
                        .map(({ width, height }) => [width, height]);
                const resizeObserver = new ResizeObserver((entries) => {
                    const before = measure();
                    const applications = entries.every(({ target }) => target.parentElement === node) ? [] : [apply(options)];
                    Queue.offerAllUnsafe(queue, applications);
                    [observeChildren]
                        .filter(() => applications.length === 0 || !Equal.equals(before, measure()))
                        .forEach((observe) => {
                            resizeObserver.disconnect();
                            MutableRef.set(frame, requestAnimationFrame(observe));
                        });
                });
                const observeChildren = () => {
                    resizeObserver.disconnect();
                    watched().forEach((element) => {
                        resizeObserver.observe(element);
                    });
                };
                const mutationObserver = new MutationObserver(observeChildren);
                mutationObserver.observe(node, { childList: true, characterData: true, subtree: true });
                observeChildren();
                return () => {
                    cancelAnimationFrame(MutableRef.get(frame));
                    mutationObserver.disconnect();
                    resizeObserver.disconnect();
                };
            }),
            Effect.sync,
        ),
    ).pipe(Stream.changesWith(Schema.toEquivalence(Message))),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Overflow = Object.assign((options: typeof Options.Type) => OverflowMount({ options }), { Message, Options });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Overflow };
