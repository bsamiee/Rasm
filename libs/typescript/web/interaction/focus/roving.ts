import { Array, Number, Option, Order, Record, Schema, type Stream, Struct, UndefinedOr } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Typeahead } from 'effect/ui/kit';
import { track } from '#/track';

// --- [VALUES] --------------------------------------------------------------------------

const item = 'data-roving-item';

const widget = 'data-roving-widget';

const area = 'data-roving';

const keepsArrows = [
    ':read-write',
    'select',
    'input:not([type=button], [type=checkbox], [type=color], [type=file], [type=image], [type=reset], [type=submit])',
    ...['combobox', 'grid', 'listbox', 'menu', 'menubar', 'radiogroup', 'separator', 'slider', 'spinbutton', 'tablist', 'toolbar', 'tree', 'treegrid'].map((role) => `[role=${role}]`),
].join(', ');

const axes = { x: { start: 'left', end: 'right', low: 'top', high: 'bottom', extent: 'width', sameRow: true }, y: { start: 'top', end: 'bottom', low: 'left', high: 'right', extent: 'height', sameRow: false } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({
    current: Schema.optional(Schema.String),
    wrap: Schema.optional(Schema.Boolean),
    typeahead: Schema.optional(Schema.Boolean),
    order: Schema.optional(Schema.Struct({ ids: Schema.Array(Schema.String), lanes: Schema.Int })),
    seek: Schema.optional(Schema.Struct({ id: Schema.String, request: Schema.Int })),
});

const Event = UiSchema.TaggedEnum({ Moved: { id: Schema.String, shift: Schema.Boolean, keep: Schema.Boolean }, Activated: { id: Schema.String }, Toggled: { id: Schema.String, shift: Schema.Boolean }, Sought: { id: Schema.String } });

interface Search {
    readonly placed: readonly (readonly [element: HTMLElement, rect: DOMRect])[];
    readonly origin: DOMRect;
    readonly box: DOMRect;
    readonly rtl: boolean;
}

interface Held {
    readonly id?: string | undefined;
    readonly at?: { readonly row: HTMLElement; readonly index: number } | undefined;
    readonly to?: HTMLElement | undefined;
    readonly sought?: string | undefined;
    readonly request?: number | undefined;
    readonly current?: string | undefined;
    readonly stop?: string | undefined;
    readonly keys?: { readonly shift: boolean; readonly keep: boolean } | undefined;
    readonly typed: Typeahead.State;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GEOMETRY]

const shared = (one: DOMRect, other: DOMRect, low: 'left' | 'top', high: 'right' | 'bottom') => {
    const smaller = Number.min(one[high] - one[low], other[high] - other[low]);
    return smaller > 0 ? Number.max(0, Number.min(one[high], other[high]) - Number.max(one[low], other[low])) / smaller : 0;
};

const nearest = ({ placed }: Search, distance: (rect: DOMRect) => number): Option.Option<HTMLElement> => {
    const reached = placed.map(([element, rect]) => ({ element, score: distance(rect) })).filter(({ score }) => score < Infinity);
    const closest = Order.mapInput(Number.Order, ({ score }: (typeof reached)[number]) => score);
    return Array.match(reached, { onEmpty: Option.none, onNonEmpty: (found) => Option.some(Array.min(found, closest).element) });
};

const toward =
    (axis: keyof typeof axes, sign: 1 | -1, laps = 0) =>
    (search: Search) => {
        const { start, end, low, high, extent, sameRow } = axes[axis];
        const { origin, box } = search;
        const size = origin[high] - origin[low];
        const edge = (sign > 0 ? origin[end] : origin[start]) - sign * laps * (box[extent] + size);
        return nearest(search, (rect) => {
            const gap = sign * ((sign > 0 ? rect[start] : rect[end]) - edge);
            const apart = Number.max(0, Number.max(rect[low] - origin[high], origin[low] - rect[high]));
            const beside = shared(rect, origin, low, high);
            const behind = gap < Number.min(origin[end] - origin[start], rect[end] - rect[start]) / -2;
            return behind || (sameRow && beside < 0.5) ? Infinity : Math.hypot(Number.max(0, gap), apart) + apart * 2 - beside * 5;
        });
    };

const listEdge =
    (edge: 'start' | 'end') =>
    ({ placed }: Search) =>
        Option.map(edge === 'start' ? Array.head(placed) : Array.last(placed), ([element]) => element);

const rowEdge = (edge: 'start' | 'end') => (search: Search) => {
    const { origin, placed, rtl } = search;
    const row = placed.filter(([, rect]) => shared(rect, origin, 'top', 'bottom') >= 0.5);
    return row.length > 1 ? nearest({ ...search, placed: row }, (rect) => ((edge === 'start') === rtl ? -rect.right : rect.left)) : listEdge(edge)(search);
};

const page = (sign: 1 | -1) => (search: Search) =>
    nearest(search, (rect) => {
        const gap = sign * (rect.top - search.origin.top);
        return gap <= 0 || gap > search.box.height ? Infinity : search.box.height - gap + Math.abs(rect.left - search.origin.left) * 2;
    });

const steps: Record.ReadonlyRecord<string, readonly [step: (search: Search) => Option.Option<HTMLElement>, lap?: (search: Search) => Option.Option<HTMLElement>]> = {
    ArrowLeft: [toward('x', -1), toward('x', -1, 1)],
    ArrowRight: [toward('x', 1), toward('x', 1, 1)],
    ArrowUp: [toward('y', -1), toward('y', -1, 1)],
    ArrowDown: [toward('y', 1), toward('y', 1, 1)],
    PageUp: [page(-1)],
    PageDown: [page(1)],
    Home: [rowEdge('start')],
    End: [rowEdge('end')],
    'Control+Home': [listEdge('start')],
    'Control+End': [listEdge('end')],
};

// --- [ELEMENTS]

const marked = (root: Element, mark: string) => {
    const region = root.closest(`[${area}]`);
    return Array.fromIterable(root.querySelectorAll<HTMLElement>(`[${mark}]`)).filter((element) => element.parentElement?.closest(`[${area}]`) === region);
};

const reachable = (element: HTMLElement) => element.checkVisibility({ visibilityProperty: true }) && !element.matches(':disabled');

const rowsOf = (node: Element) => marked(node, item).filter(reachable);

const widgets = (row: HTMLElement) => marked(row, widget).filter(reachable);

const outer = (row: HTMLElement) => widgets(row).filter((element) => element.getAttribute(widget) !== 'inner');

const holder = (row: HTMLElement): HTMLElement => {
    const [first, second] = outer(row);
    return first === undefined || second !== undefined || first.matches(keepsArrows) ? row : first;
};

const place = (node: HTMLElement, current: string | undefined): void => {
    const rows = marked(node, item);
    const focused = Array.findFirst(rows, (row) => row.matches(':focus-within'));
    const stops = focused.pipe(
        Option.filter((row) => !row.matches(':focus') && !holder(row).matches(':focus')),
        Option.match({
            onSome: widgets,
            onNone: () =>
                focused.pipe(
                    Option.orElse(() => Array.findFirst(rows, (row) => row.getAttribute(item) === current && reachable(row))),
                    Option.orElse(() => Array.findFirst(rows, reachable)),
                    Option.map(holder),
                    Option.toArray,
                ),
        }),
    );
    const held = new Set(stops);
    [...rows, ...marked(node, widget)]
        .map((element) => ({ element, stop: held.has(element) ? '0' : '-1' }))
        .filter(({ element, stop }) => element.getAttribute('tabindex') !== stop)
        .forEach(({ element, stop }) => element.setAttribute('tabindex', stop));
};

// --- [KEYS]

const search = (node: HTMLElement, row: HTMLElement): Search => ({ placed: rowsOf(node).map((element) => [element, element.getBoundingClientRect()]), origin: row.getBoundingClientRect(), box: node.getBoundingClientRect(), rtl: node.matches(':dir(rtl)') });

const move = (node: HTMLElement, row: HTMLElement, { key, ctrlKey }: KeyboardEvent, wrap: boolean): Option.Option<HTMLElement> =>
    Option.orElse(ctrlKey ? Record.get(steps, `Control+${key}`) : Option.none(), () => Record.get(steps, key)).pipe(
        Option.flatMap(([step, lap]) => {
            const from = search(node, row);
            return Option.orElse(step(from), () => (wrap ? (lap?.(from) ?? Option.none()) : Option.none()));
        }),
        Option.map(holder),
    );

const type = (node: HTMLElement, row: HTMLElement, key: string, typed: Typeahead.State) => {
    const rows = rowsOf(node);
    const labels = rows.map((element) => ({ label: (element.ariaLabel ?? element.textContent).trim() }));
    const { state, index } = Typeahead.step(typed, key, labels, rows.indexOf(row));
    return { typed: state, to: Array.get(rows, index).pipe(Option.map(holder), Option.getOrUndefined) };
};

const stride = (node: HTMLElement, state: Held, event: KeyboardEvent, { order, wrap = false }: typeof Args.Type, from: string) => {
    const { ids = [], lanes = 1 } = order ?? {};
    const last = ids.length - 1;
    const { key, ctrlKey } = event;
    const drawn = rowsOf(node);
    const at = ids.indexOf(from);
    const height = drawn[0]?.getBoundingClientRect().height ?? node.clientHeight;
    const paged = Number.max(1, Math.floor(node.clientHeight / height)) * lanes;
    const ends = ctrlKey || lanes === 1 ? { Home: 0, End: last } : {};
    const strides: Record.ReadonlyRecord<string, number> = { ArrowUp: at - lanes, ArrowDown: at + lanes, PageUp: Number.max(at % lanes, at - paged), PageDown: Number.min(ids.length - lanes + (at % lanes), at + paged), ...ends };
    const keys = { shift: event.shiftKey, keep: event.altKey || ctrlKey };
    const stays = Math.floor(at / lanes) < Math.floor(last / lanes) && key === 'ArrowDown' ? last : at;
    const within = (index: number) => (Number.between(index, { minimum: 0, maximum: last }) ? index : stays);
    return (at === -1 ? Option.none() : Record.get(strides, key)).pipe(
        Option.flatMap((index) => Array.get(ids, wrap ? (index + ids.length) % ids.length : within(index))),
        Option.map((id) =>
            Option.match(
                Array.findFirst(drawn, (row) => row.getAttribute(item) === id),
                { onNone: () => ({ state: { ...state, sought: id, keys }, emit: [Event.Sought({ id })], take: true }), onSome: (row) => ({ state: { ...state, to: holder(row), sought: undefined, keys }, emit: Array.empty<typeof Event.Type>(), take: true }) },
            ),
        ),
    );
};

const press = (node: HTMLElement, state: Held, event: KeyboardEvent, args: typeof Args.Type) =>
    Option.gen(function* () {
        const { wrap = false, typeahead = false } = args;
        const { target, key, shiftKey, altKey, ctrlKey } = event;
        const focused = yield* Option.liftPredicate(target, (hit): hit is HTMLElement => hit instanceof HTMLElement && !event.isComposing && !event.metaKey);
        const row = yield* Option.fromNullOr(focused.closest<HTMLElement>(`[${item}]`)).pipe(Option.filter((element) => marked(node, item).includes(element)));
        const id = row.getAttribute(item) ?? '';
        const holds = focused === holder(row);
        const keys = { shift: shiftKey, keep: altKey || ctrlKey };
        const goes = (to: HTMLElement) => ({ state: { ...state, to, keys, sought: undefined }, take: true });
        const reports = (report: typeof Event.Type) => ({ state, emit: [report], take: true });
        const leaves = () => Option.map(Array.head(row.querySelector('[aria-expanded="true"]') === null ? [row] : []), goes);
        const own: Record.ReadonlyRecord<string, () => Option.Option<ReturnType<typeof goes> | ReturnType<typeof reports>>> = holds
            ? {
                  Enter: () =>
                      Array.head(outer(row)).pipe(
                          Option.map(goes),
                          Option.orElseSome(() => reports(Event.Activated({ id }))),
                      ),
                  F2: () => Option.map(Array.head(widgets(row)), goes),
                  ' ': () => Option.some(reports(Event.Toggled({ id, shift: shiftKey }))),
              }
            : { Escape: leaves, F2: leaves };
        const typing = typeahead && holds && !altKey && !ctrlKey && (key === ' ' ? Typeahead.isTyping(state.typed) : key.length === 1);
        const goesOn = () => Option.orElse(stride(node, state, event, args, state.sought ?? id), () => Option.map(move(node, row, event, wrap), goes));
        const acts = () =>
            (holds && focused.matches('button, summary, a[href], input') && key !== 'F2' ? Option.none() : Record.get(own, key)).pipe(
                Option.flatMap((act) => act()),
                Option.orElse(() => (holds ? goesOn() : Option.none())),
            );
        return typing ? { state: { ...state, ...type(node, row, key, state.typed), keys: { shift: false, keep: false } }, take: true, after: '750 millis' as const } : yield* acts();
    });

const rested = (state: Held): Held => Struct.pick(state, ['typed', 'request', 'current', 'stop']);

const recover = (node: HTMLElement, state: Held, { current, seek }: typeof Args.Type) => {
    const rows = rowsOf(node);
    const placed = current === state.current ? state : { ...state, current, stop: current };
    const asked = seek === undefined || seek.request === state.request ? placed : { ...placed, sought: seek.id, request: seek.request };
    const found = rows.find((row) => row.getAttribute(item) === asked.sought);
    const lost = state.at !== undefined && !state.at.row.isConnected && node.ownerDocument.activeElement === node.ownerDocument.body ? rows[Number.min(state.at.index, rows.length - 1)] : undefined;
    const to = UndefinedOr.map(found ?? lost, holder);
    return to === undefined && asked === state ? undefined : { state: { ...asked, to, sought: found === undefined ? asked.sought : undefined, at: lost === undefined ? state.at : undefined } };
};

const stream = (node: HTMLElement, args: typeof Args.Type, changes?: Stream.Stream<typeof Args.Type>): Stream.Stream<typeof Event.Type> =>
    track<typeof Args.Type, Held, typeof Event.Type>(
        {
            initial: { typed: Typeahead.initial },
            listeners: [
                [node.ownerDocument, { keydown: (state, event, now) => (state.sought !== undefined && event.target === node.ownerDocument.body ? Option.getOrUndefined(stride(node, state, event, now, state.sought)) : undefined) }, { capture: true }],
                [node, { keydown: (state, event, now) => Option.getOrUndefined(press(node, state, event, now)), pointerdown: (state) => ({ state: { ...state, keys: { shift: false, keep: true } } }) }, { capture: true }],
                [
                    node,
                    {
                        focusin: (state, { target }) => {
                            const focused = target instanceof HTMLElement ? target : node;
                            const rows = marked(node, item);
                            const index = rows.findIndex((row) => row.contains(focused));
                            const row = rows[index];
                            const id = row?.getAttribute(item) ?? state.id;
                            const keys = state.keys ?? { shift: false, keep: !focused.matches(':focus-visible') };
                            return { state: { ...rested(state), id, stop: id, at: row && { row, index } }, emit: id === undefined || id === state.id ? [] : [Event.Moved({ id, ...keys })] };
                        },
                        focusout: (state, { relatedTarget }) => (relatedTarget instanceof Node && !node.contains(relatedTarget) ? { state: rested(state) } : undefined),
                    },
                ],
            ],
            elapsed: (state) => ({ state: { ...state, typed: Typeahead.reset(state.typed) } }),
            flushed: (state, now) => recover(node, state, now),
            draw: ({ to, stop }, before, { current }) => {
                const target = to === before.to ? undefined : to;
                node.setAttribute(area, '');
                target?.focus({ preventScroll: true });
                target?.scrollIntoView({ block: 'nearest', inline: 'nearest' });
                place(node, stop ?? current);
            },
        },
        args,
        changes,
    );

const RovingFocus = Object.assign(Mount.makeStream('RovingFocus', { args: Args }, stream), { Args, Event, stream, item, widget });

// --- [EXPORTS] -------------------------------------------------------------------------

export { RovingFocus };
