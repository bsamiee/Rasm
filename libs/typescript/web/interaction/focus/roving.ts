import { Array, type Duration, Number, Option, Record, Schema, Stream, UndefinedOr } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { HtmlMount } from 'effect/ui/html';
import { Typeahead } from 'effect/ui/kit';
import { Boxes } from '#/boxes';
import { scrollContainers } from '#/scroll/containers';
import { track } from '#/track';

// --- [VALUES] --------------------------------------------------------------------------

const item = 'data-roving-item';

const widget = 'data-roving-widget';

const area = 'data-roving';

const arrowKeyElements = [
    ':read-write',
    'select',
    'input:not([type=button], [type=checkbox], [type=color], [type=file], [type=image], [type=reset], [type=submit])',
    ...['combobox', 'grid', 'listbox', 'menu', 'menubar', 'radiogroup', 'separator', 'slider', 'spinbutton', 'tablist', 'toolbar', 'tree', 'treegrid'].map((role) => `[role=${role}]`),
].join(', ');

const vertical: ReadonlySet<string> = new Set(['ArrowUp', 'ArrowDown', 'PageUp', 'PageDown']);

const steps: Record.ReadonlyRecord<string, ReturnType<typeof Boxes.toward>> = {
    ArrowLeft: Boxes.toward('inline', -1),
    ArrowRight: Boxes.toward('inline', 1),
    ArrowUp: Boxes.toward('block', -1),
    ArrowDown: Boxes.toward('block', 1),
    PageUp: Boxes.page(-1),
    PageDown: Boxes.page(1),
    Home: Boxes.rowEnd('start'),
    End: Boxes.rowEnd('end'),
    'Control+Home': Boxes.listEnd('start'),
    'Control+End': Boxes.listEnd('end'),
};

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({
    current: Schema.optional(Schema.String),
    wrap: Schema.optional(Schema.Boolean),
    typeahead: Schema.optional(Schema.Union([Schema.Boolean, Schema.Duration])),
    order: Schema.optional(Schema.Struct({ groups: Schema.String.pipe(Schema.Array, Schema.Array), lanes: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))) })),
    focus: Schema.optional(Schema.Struct({ id: Schema.String, request: Schema.Int })),
});

const Event = UiSchema.TaggedEnum({ Moved: { id: Schema.String, shift: Schema.Boolean, keepSelection: Schema.Boolean }, Picked: { id: Schema.String }, Toggled: { id: Schema.String, shift: Schema.Boolean }, RequestedScroll: { id: Schema.String } });

interface Lane {
    readonly column: number;
    readonly left: number;
    readonly right: number;
}

interface State {
    readonly id?: string | undefined;
    readonly focusedItem?: { readonly focused: HTMLElement; readonly index: number } | undefined;
    readonly lane?: Lane | undefined;
    readonly pressed?: boolean;
    readonly pendingMove?: { readonly shift: boolean; readonly keepSelection: boolean } | undefined;
    readonly pendingId?: string | undefined;
    readonly request?: number | undefined;
    readonly current?: string | undefined;
    readonly tabStop?: string | undefined;
    readonly typed: Typeahead.State;
}

interface Press {
    readonly node: HTMLElement;
    readonly row: HTMLElement;
    readonly focused: HTMLElement;
    readonly event: KeyboardEvent;
    readonly key: string;
    readonly args: typeof Args.Type;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ELEMENTS]

const elementsWith = (root: Element, mark: string) => Array.fromIterable(root.querySelectorAll<HTMLElement>(`[${mark}]:not(:scope [${area}] *)`));

const isReachable = (element: HTMLElement) => element.checkVisibility({ visibilityProperty: true }) && !element.matches(':disabled');

const rowsOf = (node: Element) => elementsWith(node, item).filter(isReachable);

const idOf = (row: Element) => row.getAttribute(item) ?? '';

const widgets = (row: HTMLElement) => elementsWith(row, widget).filter(isReachable);

const rowWidgets = (row: HTMLElement) => widgets(row).filter((element) => element.getAttribute(widget) !== 'inner');

const focusTargetOf = (row: HTMLElement): HTMLElement => {
    const [first, second] = rowWidgets(row);
    return first === undefined || second !== undefined || first.matches(arrowKeyElements) ? row : first;
};

const stopOf = (node: Element, id: string | undefined): HTMLElement | undefined => {
    const rows = elementsWith(node, item);
    return rows.find((row) => idOf(row) === id && isReachable(row)) ?? rows.find(isReachable);
};

const updateTabStops = (node: HTMLElement, id: string | undefined): void => {
    const rows = elementsWith(node, item);
    const focused = rows.find((row) => row.matches(':focus-within'));
    const entered = focused !== undefined && !focused.matches(':focus') && !focusTargetOf(focused).matches(':focus');
    const stops = new Set(entered ? widgets(focused) : Array.fromNullishOr(focused ?? stopOf(node, id)).map(focusTargetOf));
    [...rows, ...elementsWith(node, widget)]
        .map((element) => ({ element, tabindex: stops.has(element) ? '0' : '-1' }))
        .filter(({ element, tabindex }) => element.getAttribute('tabindex') !== tabindex)
        .forEach(({ element, tabindex }) => element.setAttribute('tabindex', tabindex));
};

const viewOf = (node: HTMLElement) => Boxes.meet([node.getBoundingClientRect(), ...scrollContainers(node).map(({ visible }) => visible())]);

const reveal = (element: HTMLElement): void => {
    element.focus({ preventScroll: true });
    element.scrollIntoView({ block: 'nearest', inline: 'nearest' });
};

const textOf = (node: Node): string => {
    const visibleNodes = Array.fromIterable(node.childNodes).filter((child) => !(child instanceof Element && child.ariaHidden === 'true'));
    return node instanceof Text ? node.data : visibleNodes.map(textOf).join('');
};

const isKeyHandled = (field: HTMLElement, { key, shiftKey }: KeyboardEvent): boolean => {
    const { selectionStart, selectionEnd, value } = field instanceof HTMLInputElement || field instanceof HTMLTextAreaElement ? field : { selectionStart: null, selectionEnd: null, value: '' };
    const back = getComputedStyle(field).direction === 'rtl' ? 'ArrowRight' : 'ArrowLeft';
    const edge = key === back || key === 'ArrowUp' ? 0 : value.length;
    return field.matches(arrowKeyElements) && (shiftKey || !key.startsWith('Arrow') || selectionStart !== selectionEnd || selectionStart !== edge);
};

// --- [MOVEMENT]

const laneOf = ({ node, row, args: { order } }: Press): Lane => {
    const { groups = [], lanes = 1 } = order ?? {};
    const start = node.getBoundingClientRect().left - node.scrollLeft;
    const { left, right } = row.getBoundingClientRect();
    const indexInGroup = Array.findFirst(groups, (ids) => Array.findFirstIndex(ids, (id) => id === idOf(row)));
    return { column: Option.getOrElse(indexInGroup, () => 0) % lanes, left: left - start, right: right - start };
};

const lineOf = (node: HTMLElement, from: string, { key, ctrlKey }: KeyboardEvent, { order, wrap = false }: typeof Args.Type, column: number): Option.Option<HTMLElement | typeof Event.Type> => {
    const { groups = [], lanes = 1 } = order ?? {};
    const [total, spans] = Array.mapAccum(groups, 0, (first, ids) => [first + Math.ceil(ids.length / lanes), { ids, first }]);
    const last = total - 1;
    const idAt = (line: number, lane: number) => Array.findLast(spans, ({ ids, first }) => (first <= line ? Array.get(ids, Number.min((line - first) * lanes + lane, ids.length - 1)) : Option.none()));
    const lineAt = (id: string) =>
        Array.findFirst(spans, ({ ids, first }) =>
            Option.map(
                Array.findFirstIndex(ids, (candidate) => candidate === id),
                (index) => first + Math.floor(index / lanes),
            ),
        );
    return lineAt(from).pipe(
        Option.flatMap((line) => {
            const { top, bottom } = viewOf(node);
            const visibleRows = rowsOf(node).filter((row) => {
                const box = row.getBoundingClientRect();
                return Number.between((box.top + box.bottom) / 2, { minimum: top, maximum: bottom });
            });
            const page = Number.max(1, new Set(visibleRows.map((row) => Option.getOrUndefined(lineAt(idOf(row))))).size);
            const goals: Record.ReadonlyRecord<string, readonly [line: number, lane: number]> = {
                ArrowUp: [line - 1, column],
                ArrowDown: [line + 1, column],
                PageUp: [Number.max(0, line - page), column],
                PageDown: [Number.min(last, line + page), column],
                ...((ctrlKey || lanes === 1) && { Home: [0, 0], End: [last, lanes - 1] }),
            };
            return Record.get(goals, key);
        }),
        Option.flatMap(([line, lane]) => idAt(wrap ? (line + total) % total : Number.clamp(line, { minimum: 0, maximum: last }), lane)),
        Option.filter((id) => id !== from),
        Option.map((id) =>
            UndefinedOr.match(
                rowsOf(node).find((row) => idOf(row) === id),
                { onUndefined: () => Event.RequestedScroll({ id }), onDefined: focusTargetOf },
            ),
        ),
    );
};

const findAdjacent = ({ node, row, event: { ctrlKey }, key, args: { wrap = false } }: Press, lane: Lane): Option.Option<HTMLElement> =>
    Option.orElse(ctrlKey ? Record.get(steps, `Control+${key}`) : Option.none(), () => Record.get(steps, key)).pipe(
        Option.flatMap((step) => {
            const rows = rowsOf(node);
            const { left } = node.getBoundingClientRect();
            const { top, bottom } = row.getBoundingClientRect();
            const start = left - node.scrollLeft;
            const reached = step({ boxes: rows.map((element) => element.getBoundingClientRect()), origin: { top, bottom, left: lane.left + start, right: lane.right + start }, view: viewOf(node), rtl: getComputedStyle(node).direction === 'rtl', wrap });
            return Option.flatMap(reached, (index) => Array.get(rows, index));
        }),
        Option.filter((reached) => reached !== row),
        Option.map(focusTargetOf),
    );

// --- [KEYS]

const printable = /^(?:\P{C}|\P{ASCII}+)$/v;

const native = 'button, summary, a[href], input';

const keyActions: Record.ReadonlyRecord<string, (press: Press) => Option.Option<HTMLElement | typeof Event.Type>> = {
    Enter: ({ row, focused }) => (focused.matches(native) ? Option.none() : Option.orElseSome(Array.head(rowWidgets(row)), () => Event.Picked({ id: idOf(row) }))),
    F2: ({ row }) => Array.head(widgets(row)),
    ' ': ({ row, focused, event }) => (focused.matches(native) ? Option.none() : Option.some(Event.Toggled({ id: idOf(row), shift: event.shiftKey }))),
};

const pressOf = (node: HTMLElement, { tabStop }: State, event: KeyboardEvent, args: typeof Args.Type): Option.Option<Press> =>
    Option.gen(function* () {
        const { target, altKey, code, isComposing, metaKey } = event;
        const key = code === 'Space' ? ' ' : event.key;
        const isPageNavigation = altKey && (key === 'ArrowLeft' || key === 'ArrowRight');
        const focused = yield* Option.liftPredicate(target, (hit): hit is HTMLElement => hit instanceof HTMLElement && !(isComposing || metaKey || isPageNavigation));
        const targetRow = Option.fromNullishOr(focused === node ? stopOf(node, tabStop ?? args.current) : focused.closest<HTMLElement>(`[${item}]`));
        const row = yield* Option.filter(targetRow, ({ parentElement }) => parentElement?.closest(`[${area}]`) === node);
        return { node, row, focused, event, key, args };
    });

const outcomeOf = (press: Press, { pendingId }: State, lane: Lane): Option.Option<HTMLElement | typeof Event.Type> => {
    const { node, row, focused, event, key, args } = press;
    const isFocusTarget = focused === focusTargetOf(row) && !isKeyHandled(focused, event);
    const moves = () => Option.orElse(lineOf(node, pendingId ?? idOf(row), event, args, lane.column), () => (pendingId === undefined ? findAdjacent(press, lane) : Option.none()));
    const own = () =>
        Option.orElse(
            Option.flatMap(Record.get(keyActions, key), (act) => act(press)),
            moves,
        );
    const canReturn = isFocusTarget || focused === node ? key in steps : (key === 'Escape' || key === 'F2') && row.querySelector('[aria-expanded="true"]') === null;
    const returnTarget = canReturn ? Option.some(focused === node ? focusTargetOf(row) : row) : Option.none();
    return isFocusTarget ? own() : returnTarget;
};

const moveTo = (state: State, outcome: Option.Option<HTMLElement | typeof Event.Type>, repeat: boolean) => {
    const reports = (event: typeof Event.Type) => ({ state: Event.guards.RequestedScroll(event) ? { ...state, pendingId: event.id } : { ...state, pendingMove: undefined }, emit: repeat && !Event.guards.RequestedScroll(event) ? [] : [event], consume: true });
    return Option.match(outcome, { onNone: () => ({ state: { ...state, pendingMove: undefined } }), onSome: (reached) => (reached instanceof HTMLElement ? { state: { ...state, pendingId: undefined }, consume: true, act: () => reveal(reached) } : reports(reached)) });
};

const matchTypeahead = (press: Press, { typed: before, ...state }: State, typeahead: true | Duration.Duration) => {
    const { node, row, focused, key } = press;
    const rows = rowsOf(node);
    const labels = rows.map((element) => ({ label: (element.ariaLabel ?? textOf(element)).trim() }));
    const { state: typed, index } = Typeahead.step(before, key, labels, focused === node ? -1 : rows.indexOf(row));
    const reached = Option.some(focusTargetOf(rows[index] ?? row));
    return { ...moveTo({ ...state, typed, lane: undefined, pendingMove: { shift: false, keepSelection: false } }, reached, false), after: typeahead === true ? ('750 millis' as const) : typeahead };
};

const answer = (node: HTMLElement, state: State, event: KeyboardEvent, args: typeof Args.Type) =>
    Option.map(pressOf(node, state, event, args), (press) => {
        const { row, focused, key } = press;
        const { typeahead = false } = args;
        const { altKey, ctrlKey, shiftKey, repeat } = event;
        const isTyping = !(altKey || ctrlKey) && (focused === node || (focused === focusTargetOf(row) && !isKeyHandled(focused, event))) && (key === ' ' ? Typeahead.isTyping(state.typed) : printable.test(key));
        const own = laneOf(press);
        const lane = vertical.has(key) ? (state.lane ?? own) : undefined;
        return isTyping && typeahead !== false ? matchTypeahead(press, state, typeahead) : moveTo({ ...state, lane, pendingMove: { shift: shiftKey, keepSelection: altKey || ctrlKey } }, outcomeOf(press, state, lane ?? own), repeat);
    });

// --- [FOCUS]

const settle = (state: State) => ({ state: { ...state, pressed: false, pendingMove: undefined } });

const enter = (node: HTMLElement, state: State, { target, relatedTarget }: FocusEvent, { current }: typeof Args.Type) => {
    const focused = target instanceof HTMLElement ? target : node;
    const rows = elementsWith(node, item);
    const index = rows.findIndex((row) => row.contains(focused));
    const row = rows[index];
    const id = UndefinedOr.match(row, { onUndefined: () => state.id, onDefined: idOf });
    const { shift, keepSelection } = state.pendingMove ?? { shift: false, keepSelection: !focused.matches(':focus-visible') };
    const isEntering = focused === node && (state.pendingMove !== undefined || !(relatedTarget instanceof Node && node.contains(relatedTarget)));
    const stop = isEntering ? stopOf(node, state.tabStop ?? current) : undefined;
    return stop === undefined
        ? { state: { ...state, id, tabStop: id, focusedItem: row && { focused, index }, lane: state.pendingMove && state.lane, pendingMove: undefined, pendingId: undefined }, emit: id === undefined || id === state.id ? [] : [Event.Moved({ id, shift, keepSelection })] }
        : { state, act: () => focusTargetOf(stop).focus({ preventScroll: true }) };
};

const restoreFocus = (node: HTMLElement, state: State, { current, focus }: typeof Args.Type) => {
    const { focusedItem, id } = state;
    const { activeElement, body } = node.ownerDocument;
    const sought = focus === undefined || focus.request === state.request ? state.pendingId : focus.id;
    const removed = focusedItem !== undefined && (activeElement === body || focusedItem.focused.matches(':focus')) && !isReachable(focusedItem.focused) ? focusedItem : undefined;
    const rows = sought === undefined && removed === undefined ? [] : rowsOf(node);
    const requestedRow = rows.find((row) => idOf(row) === sought);
    const replacement = removed && (rows.find((row) => idOf(row) === id) ?? rows[Number.min(removed.index, rows.length - 1)]);
    const next = { ...state, current, tabStop: current === state.current ? state.tabStop : current, request: focus?.request ?? state.request, pendingId: requestedRow === undefined ? sought : undefined };
    return { state: next, act: () => UndefinedOr.map(requestedRow ?? replacement, (row) => reveal(focusTargetOf(row))) };
};

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<typeof Event.Type> =>
    track<typeof Args.Type, State, typeof Event.Type>(
        {
            initial: { typed: Typeahead.initial },
            listeners: [
                [
                    node.ownerDocument,
                    {
                        pointerdown: (state) => ({ state: { ...state, pressed: true, lane: undefined, pendingMove: undefined } }),
                        pointercancel: settle,
                        mouseup: settle,
                        keydown: (state, event, now) => (state.pendingId !== undefined && event.target === node.ownerDocument.body ? moveTo(state, lineOf(node, state.pendingId, event, now, state.lane?.column ?? 0), event.repeat) : undefined),
                    },
                    { capture: true },
                ],
                [node, { pointerdown: (state) => ({ state: { ...state, pendingMove: { shift: false, keepSelection: true } } }), keydown: (state, event, now) => Option.getOrUndefined(answer(node, state, event, now)) }, { capture: true }],
                [
                    node,
                    {
                        focusin: (state, event, now) => enter(node, state, event, now),
                        focusout: (state, { relatedTarget }) => {
                            const left = relatedTarget instanceof Node ? !node.contains(relatedTarget) : state.pressed === true;
                            return left ? { state: { ...state, focusedItem: undefined, lane: undefined, pendingMove: undefined, pendingId: undefined } } : undefined;
                        },
                    },
                ],
            ],
            onElapsed: (state) => ({ state: { ...state, typed: Typeahead.reset(state.typed) } }),
            onFlush: (state, now) => restoreFocus(node, state, now),
            draw: (state, before, { current }) => {
                node.setAttribute(area, '');
                (node.hasAttribute('tabindex') ? undefined : node)?.setAttribute('tabindex', '-1');
                Array.fromNullishOr(state === before || state.tabStop !== before.tabStop || state.focusedItem !== before.focusedItem ? node : undefined).forEach((region) => updateTabStops(region, state.tabStop ?? current));
            },
        },
        args,
        Stream.zipLatestWith(changes, Stream.prepend(HtmlMount.size(node), [undefined]), (now) => now),
    );

const RovingFocus = Object.assign(Mount.makeStream('RovingFocus', { args: Args }, stream), { Args, Event, stream, item, widget });

// --- [EXPORTS] -------------------------------------------------------------------------

export { RovingFocus };
