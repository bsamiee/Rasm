import type { ChartFocusMatch, ChartFocusState, ChartMarkState, ChartMarkStateContext, ChartMarkStateStyle, ChartMarkStateValue, ChartPoint, SceneGroup, SceneNode, SceneRect } from '@tanstack/charts/types';
import { Array, Equal, Match, Number, Option, Predicate, Record, Reducer, Struct } from 'effect';
import { ownersOf } from '#/scene/owners';

// --- [TYPES] ---------------------------------------------------------------------------

type States = NonNullable<SceneGroup['states']>;

interface Resolve extends Struct.Lambda {
    <A extends string | number | readonly unknown[] | undefined>(value: ChartMarkStateValue<unknown, A>): A;
    readonly '~lambda.out': Exclude<this['~lambda.in'], (context: never) => unknown>;
}

type Changes = { readonly [Key in keyof ChartMarkStateStyle]: Exclude<ChartMarkStateStyle[Key], (context: never) => unknown> };

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GEOMETRY]

const insetRect = ({ x, y, width, height, inset = 0, insetAxis = 'xy', maxThickness = Number.Number.POSITIVE_INFINITY }: SceneRect, next = inset) => {
    const across = { x: width, y: height, xy: 0 }[insetAxis];
    const change = Math.max(next, (across + inset * 2 - maxThickness) / 2, 0) - inset;
    const horizontal = insetAxis === 'y' ? 0 : change;
    const vertical = insetAxis === 'x' ? 0 : change;
    return { x: x + horizontal, y: y + vertical, width: Number.max(0, width - horizontal * 2), height: Number.max(0, height - vertical * 2), inset: inset + change };
};

const reshape = (node: SceneNode, { r, radius, inset, dx = 0, dy = 0, fontSize, fontWeight, rotate, ...paint }: Changes): SceneNode =>
    Match.value<SceneNode>({ ...node, style: { ...node.style, ...paint } }).pipe(
        Match.when({ kind: 'dot' }, (dot) => ({ ...dot, x: dot.x + dx, y: dot.y + dy, radius: r ?? dot.radius })),
        Match.when({ kind: 'label' }, (label) => ({ ...label, x: label.x + dx, y: label.y + dy, ...Record.getSomes(Record.map({ fontSize, fontWeight, rotate }, Option.fromUndefinedOr)) })),
        Match.when({ kind: 'rect' }, (rect) => {
            const box = insetRect(rect, inset);
            return { ...rect, ...box, x: box.x + dx, y: box.y + dy, ...(radius !== undefined && { cornerRadii: Predicate.isNumber(radius) ? ([radius, radius, radius, radius] as const) : radius }) };
        }),
        Match.orElse((other) => other),
    );

// --- [FOCUS]

const Overlay = Reducer.make<Changes>((under, over) => ({ ...under, ...over }), {});

const matcher = (point: ChartPoint, { primary, group }: ChartFocusState) => {
    const tests: Record.ReadonlyRecord<ChartFocusMatch, () => boolean> = {
        primary: () => primary.key === point.key,
        group: () => group.some(({ key }) => key === point.key),
        key: () => primary.key === point.key || primary.datum === point.datum,
        x: () => Equal.equals(primary.xValue, point.xValue),
        y: () => Equal.equals(primary.yValue, point.yValue),
        series: () => primary.group === point.group,
    };
    return (match: ChartFocusMatch) => tests[match]();
};

const contextOf = ({ when }: ChartMarkState, contexts: readonly ChartMarkStateContext[], { source, pinned }: ChartFocusState): Option.Option<ChartMarkStateContext> => {
    const first = (test: (context: ChartMarkStateContext) => boolean) => Array.findFirst(contexts, test);
    const selected = (selector: Exclude<typeof when, (context: never) => unknown>) => {
        const { focus } = selector;
        const reached = Array.ensure(selector.source ?? source).includes(source) && (selector.pinned ?? pinned) === pinned;
        const found = focus === 'unmatched' ? Option.filter(Array.head(contexts), () => !contexts.some(({ matches }) => matches('group'))) : first(({ matches }) => matches(focus));
        return reached ? found : Option.none();
    };
    return Predicate.isFunction(when) ? first(when) : selected(when);
};

const changesOf = (points: readonly ChartPoint[], focus: ChartFocusState, { definitions, data }: Pick<States, 'definitions' | 'data'>): Changes => {
    const contexts = points.map((point) => ({ datum: point.datum, index: point.datumIndex, data, point, focus, pointer: null, matches: matcher(point, focus) }));
    const resolve = (context: ChartMarkStateContext) => Struct.map(Struct.lambda<Resolve>((value) => (typeof value === 'function' ? value(context) : value)));
    return Overlay.combineAll(
        definitions.flatMap((state) =>
            contextOf(state, contexts, focus).pipe(
                Option.map((context) => resolve(context)(state.style)),
                Option.toArray,
            ),
        ),
    );
};

const showStates = (nodes: readonly SceneNode[], focus: ChartFocusState, inherited?: States): readonly SceneNode[] =>
    nodes.map((node) => {
        const own = node.kind === 'group' ? node.states : undefined;
        const states = own ?? inherited;
        const whole = own?.target === 'group';
        const painted = whole || node.kind !== 'group';
        const shown = states === undefined || !painted ? node : reshape(node, changesOf(whole ? states.points : ownersOf(node), focus, states));
        return Match.value(shown).pipe(
            Match.when({ kind: 'group' }, (group) => ({ ...group, children: showStates(group.children, focus, whole ? undefined : states) })),
            Match.when({ kind: 'label', focusOpacity: Predicate.isFunction }, (label) => ({ ...label, style: { ...label.style, ...Record.getSomes({ opacity: Option.fromUndefinedOr(label.focusOpacity({ focus, pointer: null })) }) } })),
            Match.orElse((leaf) => leaf),
        );
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { showStates };
