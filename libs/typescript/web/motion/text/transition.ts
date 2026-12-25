import { Digits } from '@rasm/intl/digits';
import { CoordinateSpace } from '@rasm/web-interaction/coordinate-space';
import { Array, Data, Effect, FiberHandle, Function, Iterable, MutableRef, Number, Option, Result, Schema, Stream, UndefinedOr } from 'effect';
import { Mount, Renderer } from 'effect/ui';
import { Presence } from '#/presence';
import { TextSegmentation } from '#/text/segmentation';
import { MotionToken } from '#/token';

// --- [VALUES] --------------------------------------------------------------------------

const WHOLE_PIXEL = 1;

const STILL = { x: 0, y: 0 };

const RESTING = { slides: [], rolls: [], entries: [], colors: [] };

const FORCED_COLORS = '(forced-colors: active)';

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({
    transition: Schema.optionalKey(MotionToken),
    unit: Schema.optionalKey(Schema.Literals(['grapheme', 'word'])),
    numerals: Schema.optionalKey(Schema.Literals(['roll', 'text'])),
    trend: Schema.optionalKey(Schema.Literals(['value', 'up', 'down', 'nearest'])),
    turns: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThanOrEqualTo(0))),
    enter: Schema.optionalKey(Presence.Keyframe),
    exit: Schema.optionalKey(Presence.Keyframe),
});

type Span = { readonly start: number; readonly text: string };

type Point = { readonly x: number; readonly y: number };

type Place = (rect: DOMRect) => DOMRect;

type Slice = Span & { readonly node: Text; readonly path: readonly Element[]; readonly color: string };

type Moment = { readonly startTime: number };

type Motion = { readonly slides: readonly (Moment & Point)[]; readonly rolls: readonly (Moment & { readonly steps: number })[]; readonly entries: readonly Moment[]; readonly colors: readonly (Moment & { readonly from: string; readonly to: string })[] };

type Word = Span & { readonly rect: DOMRect };

type Line = Span & { readonly words: Array.NonEmptyReadonlyArray<Word> };

type PlacedUnit = Span & { readonly rect: DOMRect; readonly line: Line; readonly color: string; readonly faces: number; readonly motion: Motion; readonly exitOffset: Point | undefined };

type Snapshot = { readonly layout: Layout; readonly screen: DOMRect; readonly origin: DOMRect };

type Session = {
    readonly node: HTMLElement;
    readonly layer: HTMLElement;
    readonly options: MutableRef.MutableRef<typeof Args.Type>;
    readonly snapshot: MutableRef.MutableRef<Snapshot | undefined>;
    readonly leavingPieces: MutableRef.MutableRef<readonly (Point & { readonly piece: HTMLElement })[]>;
    readonly highlight: Highlight;
    readonly hidden: MutableRef.MutableRef<readonly StaticRange[]>;
    readonly clearAfter: (animations: readonly Animation[]) => void;
};

class Passage extends Data.Class<{ readonly slices: readonly Slice[] }> {
    readonly #owners = this.slices.flatMap(({ text }, index) => Array.makeBy(text.length, () => index));

    slicesOf({ start, text }: Span): readonly Slice[] {
        const from = start - (this.slices[0]?.start ?? 0);
        return this.slices.slice(this.#owners[from], (this.#owners[from + text.length - 1] ?? -1) + 1);
    }

    rangeOf(span: Span): StaticRange | undefined {
        return Array.match(this.slicesOf(span), {
            onEmpty: () => undefined,
            onNonEmpty: (slices) => {
                const [first] = slices;
                const last = Array.lastNonEmpty(slices);
                return new StaticRange({ startContainer: first.node, startOffset: span.start - first.start, endContainer: last.node, endOffset: span.start + span.text.length - last.start });
            },
        });
    }

    rectOf(span: Span, place: Place): DOMRect | undefined {
        return UndefinedOr.map(this.rangeOf(span), ({ startContainer, startOffset, endContainer, endOffset }) => {
            const range = document.createRange();
            range.setStart(startContainer, startOffset);
            range.setEnd(endContainer, endOffset);
            const rect = place(range.getBoundingClientRect());
            return globalThis.Number.isFinite(rect.width) && rect.width > 0 ? rect : undefined;
        });
    }

    colorOf(span: Span): string {
        return this.slicesOf(span)[0]?.color ?? '';
    }

    copyOf(line: Line): { readonly element: HTMLElement; readonly passage: Passage } {
        const end = line.start + line.text.length;
        const slices = this.slicesOf(line).map((slice) => {
            const start = Math.max(slice.start, line.start);
            const text = slice.text.slice(start - slice.start, end - slice.start);
            return { ...slice, start, text, node: document.createTextNode(text) };
        });
        return { element: createSpan(...assemble(slices)), passage: new Passage({ slices }) };
    }
}

class Layout extends Data.Class<{ readonly segmentation: TextSegmentation; readonly passage: Passage; readonly words: ReadonlyMap<number, Word>; readonly lines: readonly Line[]; readonly screen: DOMRect; readonly box: DOMRect; readonly moving: readonly (Span & { readonly motion: Motion })[] }> {
    readonly #lines = new Map(this.lines.flatMap((line) => line.words.map(({ start }) => [start, line] as const)));

    readonly #motions = new Map(this.moving.flatMap(({ start, text, motion }) => Array.makeBy(text.length, (index) => [start + index, motion] as const)));

    wordAt({ start, text }: Span): DOMRect | undefined {
        const word = this.words.get(start);
        return word?.text === text ? word.rect : undefined;
    }

    lineAt({ start }: Span): Line | undefined {
        return this.#lines.get(start) ?? this.lines.findLast((line) => line.start <= start);
    }

    motionAt({ start }: Span): Motion {
        return this.#motions.get(start) ?? RESTING;
    }

    copies(spans: readonly Span[]): ReadonlyMap<Line, ReturnType<Passage['copyOf']>> {
        return new Map([...new Set(spans.flatMap((each) => Array.fromNullishOr(this.lineAt(each))))].map((line) => [line, this.passage.copyOf(line)]));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GEOMETRY]

const centerOf = ({ left, top, width, height }: DOMRect): Point => ({ x: left + width / 2, y: top + height / 2 });

const subtract = (from: Point, to: Point): Point => ({ x: from.x - to.x, y: from.y - to.y });

const translateRect = ({ x, y, width, height }: DOMRect, delta: Point) => new DOMRect(x + delta.x, y + delta.y, width, height);

const unionOf = (rects: readonly DOMRect[]) => {
    const left = Number.ReducerMin.combineAll(rects.map((rect) => rect.left));
    const top = Number.ReducerMin.combineAll(rects.map((rect) => rect.top));
    return new DOMRect(left, top, Number.ReducerMax.combineAll(rects.map(({ right }) => right)) - left, Number.ReducerMax.combineAll(rects.map(({ bottom }) => bottom)) - top);
};

const isApart = ({ x, y }: Point) => Math.max(Math.abs(x), Math.abs(y)) * devicePixelRatio >= WHOLE_PIXEL;

const intersects = (left: DOMRect, right: DOMRect) => left.left < right.right && right.left < left.right && left.top < right.bottom && right.top < left.bottom;

const ancestorsOf = (node: Node): readonly Element[] => Array.unfold(node instanceof Element ? node : node.parentElement, (each) => Option.map(Option.fromNullishOr(each), (element) => [element, element.parentElement]));

const viewportOf = ({ defaultView }: Document): DOMRect => {
    const { innerWidth, innerHeight } = defaultView ?? globalThis;
    return new DOMRect(0, 0, innerWidth, innerHeight);
};

const planeOf = (node: HTMLElement): { readonly place: Place; readonly view: DOMRect } => {
    const { p1, p2, p3, p4 } = DOMQuad.fromRect(viewportOf(node.ownerDocument));
    const back = new CoordinateSpace(node).fromClient();
    const { a, b, c, d } = back.inverse();
    const share = Math.abs(a * d) - Math.abs(b * c);
    return {
        view: new DOMQuad(back.transformPoint(p1), back.transformPoint(p2), back.transformPoint(p3), back.transformPoint(p4)).getBounds(),
        place: (rect) => {
            const { x, y } = back.transformPoint(centerOf(rect));
            const width = (Math.abs(d) * rect.width - Math.abs(c) * rect.height) / share;
            const height = (Math.abs(a) * rect.height - Math.abs(b) * rect.width) / share;
            return new DOMRect(x - width / 2, y - height / 2, width, height);
        },
    };
};

// --- [MEASURING]

const textsIn = (node: Node, layer: Element): readonly Text[] => [...node.childNodes].flatMap((child) => (child instanceof Text ? [child] : Array.filter([child], (each) => each !== layer).flatMap((each) => textsIn(each, layer))));

const layoutOf = ({ node, layer }: Session, previous: Layout | undefined, { place } = planeOf(node)): Layout => {
    const [, slices] = Array.mapAccum(textsIn(node, layer), 0, (start, text) => {
        const path = ancestorsOf(text);
        return [start + text.data.length, { start, text: text.data, node: text, path: path.slice(0, path.indexOf(node)).toReversed(), color: getComputedStyle(path[0] ?? node).color }];
    });
    const passage = new Passage({ slices });
    const text = slices.map((slice) => slice.text).join('');
    const segmentation = TextSegmentation.of(text, node.closest<HTMLElement>('[lang]')?.lang);
    const isHorizontal = getComputedStyle(node).writingMode === 'horizontal-tb';
    const isResting = ({ start, text: line, words }: Line) => {
        const last = Array.lastNonEmpty(words);
        const rect = text.startsWith(line, start) ? passage.rectOf(last, place) : undefined;
        return rect !== undefined && !isApart(subtract(centerOf(rect), centerOf(last.rect)));
    };
    const resting = new Map((previous?.lines ?? []).filter(isResting).flatMap((line) => line.words.map((word) => [word.start, word])));
    const words = segmentation.words
        .filter(({ kind }) => isHorizontal && kind !== 'space')
        .flatMap(({ start, text: word }) => {
            const snapshot = resting.get(start);
            return snapshot?.text === word ? [snapshot] : Array.fromNullishOr(passage.rectOf({ start, text: word }, place)).map((rect) => ({ start, text: word, rect }));
        });
    const rows = Array.match(words, { onEmpty: () => [], onNonEmpty: Array.groupWith((left, right) => centerOf(right.rect).y > left.rect.top && centerOf(right.rect).y < left.rect.bottom) });
    const screen = node.getBoundingClientRect();
    return new Layout({
        segmentation,
        passage,
        screen,
        box: place(screen),
        words: new Map(words.map((word) => [word.start, word])),
        lines: rows.map((row) => {
            const last = Array.lastNonEmpty(row);
            return { start: row[0].start, text: text.slice(row[0].start, last.start + last.text.length), words: row };
        }),
        moving: previous?.segmentation.text === text ? previous.moving : [],
    });
};

const isPlain = ({ node }: Session): boolean => {
    const selection = node.ownerDocument.getSelection();
    return matchMedia(FORCED_COLORS).matches || !intersects(node.getBoundingClientRect(), viewportOf(node.ownerDocument)) || (selection !== null && !selection.isCollapsed && selection.getRangeAt(0).intersectsNode(node));
};

const capture = (session: Session): void => {
    const screen = session.node.getBoundingClientRect();
    MutableRef.update(session.snapshot, (snapshot) => (isPlain(session) ? undefined : { screen, origin: session.layer.getBoundingClientRect(), layout: snapshot?.layout.screen.width === screen.width && snapshot.layout.screen.height === screen.height ? snapshot.layout : layoutOf(session, snapshot?.layout) }));
};

// --- [DRAWING]

const createSpan = (...children: readonly Node[]) => {
    const element = document.createElement('span');
    element.append(...children);
    return element;
};

const assemble = (slices: readonly (Pick<Slice, 'path'> & { readonly node: Node })[], depth = 0): readonly Node[] =>
    Array.match(slices, { onEmpty: () => [], onNonEmpty: Array.groupWith((left, right) => left.path[depth] !== undefined && left.path[depth] === right.path[depth]) }).map((run) =>
        UndefinedOr.match(run[0].path[depth], {
            onUndefined: () => run[0].node,
            onDefined: (element) => {
                const shell = document.importNode(element, false);
                shell.removeAttribute('id');
                shell.append(...assemble(run, depth + 1));
                return shell;
            },
        }),
    );

const play = (element: Element, frames: PropertyIndexedKeyframes, timing: KeyframeAnimationOptions, { startTime }: Moment): Animation => Object.assign(element.animate(frames, timing), { startTime });

const wheelOf = ({ text, rect, motion: { rolls }, faces, exitOffset }: PlacedUnit, timing: KeyframeAnimationOptions) => {
    const face = globalThis.Number(Digits.fold(text));
    const zero = (text.codePointAt(0) ?? 0) - face;
    const goal = exitOffset === undefined ? face : 0;
    const countSteps = (sign: number) => 1 + Number.sumAll(rolls.map(({ steps }) => Math.max(0, steps * sign)));
    const strip = createSpan(
        ...Array.range(-countSteps(1), countSteps(-1)).map((index) => {
            const digit = createSpan(document.createTextNode(String.fromCodePoint(zero + Number.remainder(Number.remainder(goal + index, faces) + faces, faces))));
            digit.style.setProperty('inset-block-start', `${index * rect.height}px`);
            return digit;
        }),
    );
    const wheel = createSpan(strip);
    wheel.toggleAttribute('data-wheel', true);
    Object.assign(wheel.style, { inlineSize: `${rect.width}px`, blockSize: `${rect.height}px`, lineHeight: `${rect.height}px` });
    rolls.forEach((roll, index) => {
        play(strip, { transform: [`translateY(${roll.steps * rect.height}px)`, 'none'] }, { ...timing, composite: index === 0 ? 'replace' : 'add' }, roll);
    });
    return wheel;
};

const clipToUnit = (rect: DOMRect, neighbors: readonly DOMRect[], { element, box }: { readonly element: HTMLElement; readonly box: DOMRect }) => {
    const center = centerOf(rect).x;
    const room = (gaps: readonly number[]) => Number.ReducerMin.combineAll([rect.height, ...gaps]) / 2;
    const left = rect.left - box.left - room(neighbors.filter((other) => centerOf(other).x < center).map((other) => rect.left - other.right));
    const right = box.right - rect.right - room(neighbors.filter((other) => centerOf(other).x > center).map((other) => other.left - rect.right));
    const view = document.importNode(element, true);
    view.style.setProperty('clip-path', `inset(-100% ${right}px -100% ${left}px)`);
    return view;
};

// --- [CHANGING]

const read = (session: Session, snapshot: Snapshot) => {
    const { node } = session;
    const { transition = 'spatial', enter = {}, exit = enter, ...matching } = MutableRef.get(session.options);
    const style = getComputedStyle(node);
    const hasTravel = MotionToken.hasTravel(node);
    const before = snapshot.layout;
    const plane = planeOf(node);
    const { place, view } = plane;
    const next = layoutOf(session, before, plane);
    const elementShift = subtract(centerOf(place(snapshot.screen)), centerOf(before.box));
    const longestLine = Number.ReducerMax.combineAll([...before.lines, ...next.lines].map(({ text }) => text.length));
    const { after, left } = before.segmentation.match(next.segmentation, { ...matching, ...(!hasTravel && { numerals: 'text' }), maximumLetters: longestLine });
    const units = after.flatMap(({ from, ...unit }) => {
        const line = next.lineAt(unit);
        const rect = next.wordAt(unit) ?? next.passage.rectOf(unit, place);
        const source = Option.getOrUndefined(from);
        const color = next.passage.colorOf(unit);
        const previousRect = UndefinedOr.map(source, (each) => before.wordAt(each));
        const isStill = source !== undefined && previousRect !== undefined && rect !== undefined && unit.steps === 0 && before.motionAt(source) === RESTING && before.passage.colorOf(source) === color && !isApart(subtract(centerOf(translateRect(previousRect, elementShift)), centerOf(rect)));
        return line === undefined || rect === undefined ? [] : [{ ...unit, line, rect, color, source, isStill }];
    });
    const wasVisible = (source: Span) => before.motionAt(source) !== RESTING || Array.fromNullishOr(before.wordAt(source) ?? before.lineAt(source)?.words[0].rect).some((rect) => intersects(translateRect(rect, elementShift), view));
    const visibleUnits = units.filter(({ isStill, rect, source }) => !isStill && (intersects(rect, view) || Array.fromNullishOr(source).some(wasVisible)));
    return {
        session,
        before,
        next,
        place,
        elementShift,
        units,
        left,
        origin: place(snapshot.origin),
        poses: { enter, exit, direction: style.direction === 'rtl' ? -1 : 1 },
        timings: {
            now: globalThis.Number(document.timeline.currentTime),
            hasTravel,
            slide: MotionToken.timing(node, transition),
            fade: MotionToken.timing(node, 'effects'),
            leave: MotionToken.timing(node, 'effects-fast'),
            stagger: node.matches('[data-stagger]') ? globalThis.Number.parseFloat(style.getPropertyValue('--stagger-interval') || style.getPropertyValue('--motion-stagger') || '0') * 1000 : 0,
        },
        previousLines: before.copies([...left.filter(wasVisible), ...visibleUnits.flatMap(({ source }) => Array.fromNullishOr(source).filter((each) => before.wordAt(each) === undefined))]),
        currentLines: next.copies(visibleUnits),
    };
};

const stage = ({ session: { node, layer }, previousLines, currentLines }: ReturnType<typeof read>): void => {
    layer.append(...[...previousLines.values(), ...currentLines.values()].map(({ element }) => element));
    node.append(layer);
};

const isNear = Array.makeEquivalence<Moment & Point>((left, right) => left.startTime === right.startTime && Math.abs(left.x - right.x) <= WHOLE_PIXEL && Math.abs(left.y - right.y) <= WHOLE_PIXEL);

const isSame = Array.makeEquivalence<Moment & { readonly from?: string }>((left, right) => left.startTime === right.startTime && left.from === right.from);

const isJoined = (left: PlacedUnit, right: PlacedUnit) =>
    left.line === right.line &&
    left.color === right.color &&
    left.motion.rolls.length + right.motion.rolls.length === 0 &&
    isSame(left.motion.entries, right.motion.entries) &&
    isSame(left.motion.colors, right.motion.colors) &&
    isNear([...left.motion.slides, { ...(left.exitOffset ?? STILL), startTime: 0 }], [...right.motion.slides, { ...(right.exitOffset ?? STILL), startTime: 0 }]);

const nearest = <A extends { readonly unit: Span; readonly line: Line | undefined }>(all: readonly A[], { start }: Span, line: Line, first: 'earlier' | 'later'): A | undefined => {
    const near = all.filter((each) => each.line === line);
    const sides = { earlier: near.findLast(({ unit }) => unit.start < start), later: near.find(({ unit }) => unit.start > start) };
    return sides[first] ?? sides.earlier ?? sides.later;
};

const compose = ({ session, before, next, place, elementShift, units, left, origin, poses, timings, previousLines, currentLines }: ReturnType<typeof read>) => {
    const { now, slide, fade, leave, hasTravel, stagger } = timings;
    const layerCenter = centerOf(place(session.layer.getBoundingClientRect()));
    const measureCopies = (copies: typeof previousLines, delta: Point) =>
        new Map(
            Iterable.map(copies, ([line, { element, passage }]) => {
                const shift = UndefinedOr.match(passage.rectOf(line.words[0], place), { onUndefined: () => delta, onDefined: (rect) => subtract(centerOf(translateRect(line.words[0].rect, delta)), centerOf(rect)) });
                return [line, { element, passage, shift, box: translateRect(place(element.getBoundingClientRect()), shift) }] as const;
            }),
        );
    const previousCopies = measureCopies(previousLines, elementShift);
    const currentCopies = measureCopies(currentLines, STILL);
    const rectBefore = (each: Span) => {
        const copy = UndefinedOr.map(before.lineAt(each), (line) => previousCopies.get(line));
        const letter = copy?.passage.rectOf(each, place);
        return UndefinedOr.map(before.wordAt(each), (word) => translateRect(word, elementShift)) ?? (copy !== undefined && letter !== undefined ? translateRect(letter, copy.shift) : undefined);
    };
    const filterRunning = <A extends Moment>(all: readonly A[], duration: number) => all.filter(({ startTime }) => now < startTime + duration);
    const toRunningMotion = ({ slides, rolls, entries, colors }: Motion): Motion => ({ slides: filterRunning(slides, slide.duration), rolls: filterRunning(rolls, slide.duration), entries: filterRunning(entries, Math.max(slide.duration, fade.duration)), colors: filterRunning(colors, fade.duration) });
    const matched = units.flatMap(({ source, ...unit }) => {
        const from = unit.isStill ? unit.rect : UndefinedOr.map(source, rectBefore);
        return source === undefined || from === undefined ? [] : [{ ...unit, source, from, delta: unit.isStill ? STILL : subtract(centerOf(from), centerOf(unit.rect)) }];
    });
    const motions = new Map(
        matched.map(({ start, steps, color, source, delta, isStill }): readonly [number, Motion] => {
            const { slides, rolls, entries, colors } = isStill ? RESTING : toRunningMotion(before.motionAt(source));
            const from = before.passage.colorOf(source);
            return [start, isStill ? RESTING : { slides: hasTravel && isApart(delta) ? [...slides, { ...delta, startTime: now }] : slides, rolls: steps === 0 ? rolls : [...rolls, { steps, startTime: now }], entries, colors: from === color ? colors : [...colors, { from, to: color, startTime: now }] }];
        }),
    );
    const arrivals = units.filter(({ start, line }) => currentCopies.has(line) && !motions.has(start));
    const entryTime = now + (left.length === 0 ? 0 : leave.duration);
    const step = Math.min(stagger, slide.duration / Math.max(1, arrivals.length - 1));
    const entryMoments = new Map(arrivals.map(({ start }, index) => [start, { startTime: entryTime + index * step }]));
    const anchors = matched.map((unit) => ({ unit, line: unit.line }));
    const present = units.map(({ source: _, isStill: __, steps, ...unit }): PlacedUnit => ({
        ...unit,
        exitOffset: undefined,
        motion: motions.get(unit.start) ?? { slides: UndefinedOr.map(nearest(anchors, unit, unit.line, 'earlier'), ({ unit: neighbor }) => motions.get(neighbor.start))?.slides ?? [], rolls: steps === 0 ? [] : [{ steps, startTime: now }], entries: Array.fromNullishOr(entryMoments.get(unit.start)), colors: [] },
    }));
    const sources = matched.flatMap(({ source, from, delta }) => Array.fromNullishOr(before.lineAt(source)).map((line) => ({ unit: source, line, rect: from, delta })));
    const leavingUnits = left.flatMap(({ steps, ...unit }): readonly PlacedUnit[] => {
        const rect = rectBefore(unit);
        const line = before.lineAt(unit);
        const { slides, rolls, entries } = toRunningMotion(before.motionAt(unit));
        return rect === undefined || line === undefined
            ? []
            : [{ ...unit, rect, line, color: before.passage.colorOf(unit), exitOffset: hasTravel ? subtract(STILL, nearest(sources, unit, line, 'later')?.delta ?? STILL) : STILL, motion: { slides, rolls: steps === 0 ? rolls : [...rolls, { steps, startTime: now }], entries, colors: [] } }];
    });
    const movingUnits = present.filter(({ line, motion: { slides, rolls, entries, colors } }) => currentCopies.has(line) && slides.length + rolls.length + entries.length + colors.length > 0);
    const runsOf = (pieces: readonly PlacedUnit[], all: readonly { readonly line: Line; readonly rect: DOMRect }[], copies: typeof previousCopies) => {
        const lines = Map.groupBy(all, ({ line }) => line);
        return Array.match(pieces, { onEmpty: () => [], onNonEmpty: Array.groupWith(isJoined) })
            .flatMap((run) => {
                const own = new Set(run.map(({ rect }) => rect));
                const neighbors = (lines.get(run[0].line) ?? []).map(({ rect }) => rect).filter((rect) => !own.has(rect));
                const bounds = unionOf([...own]);
                const isCrossed = neighbors.some((rect) => centerOf(rect).x > bounds.left && centerOf(rect).x < bounds.right);
                return isCrossed ? run.map((each) => ({ unit: each, rect: each.rect, neighbors: [...neighbors, ...own].filter((rect) => rect !== each.rect) })) : [{ unit: run[0], rect: bounds, neighbors }];
            })
            .flatMap((run) => Array.fromNullishOr(copies.get(run.unit.line)).map((copy) => ({ ...run, copy })));
    };
    const layerShift = subtract(centerOf(origin), layerCenter);
    const remainingPieces = MutableRef.get(session.leavingPieces).filter(({ piece }) => piece.getAnimations().some(({ playState }) => playState === 'running' || playState === 'paused'));
    return { session, next, layerCenter, timings, poses, movingUnits, runs: [...runsOf(movingUnits, present, currentCopies), ...runsOf(leavingUnits, [...sources, ...leavingUnits], previousCopies)], remainingPieces: remainingPieces.map(({ piece, x, y }) => ({ piece, x: x + layerShift.x, y: y + layerShift.y })) };
};

const draw = ({ session, next, layerCenter, timings: { now, slide, fade, leave, hasTravel }, poses: { enter, exit, direction }, movingUnits, runs, remainingPieces }: ReturnType<typeof compose>): void => {
    const drawnPieces = runs.map(({ unit, rect, neighbors, copy }) => {
        const { motion, color, exitOffset } = unit;
        const isWheel = motion.rolls.length > 0;
        const corner = isWheel ? rect : copy.box;
        const piece = createSpan(...(isWheel ? assemble(next.passage.slicesOf(unit).map(({ path }) => ({ path, node: wheelOf(unit, slide) }))) : [clipToUnit(rect, neighbors, copy)]));
        const center = centerOf(rect);
        Object.assign(piece.style, { color, transformOrigin: `${center.x - corner.left}px ${center.y - corner.top}px` });
        const poses = ({ opacity = 0, filter = 'none', x = '0px', y = '0px', scale = 1, rotate = '0deg' }: typeof Presence.Keyframe.Type) => [
            { frames: { opacity, filter }, timing: exitOffset === undefined ? fade : leave },
            ...(hasTravel && !isWheel ? [{ frames: { translate: `calc(${x} * ${direction}) ${y}`, scale, rotate }, timing: slide }] : []),
        ];
        const leaves = Array.fromNullishOr(exitOffset);
        const animations = [
            ...motion.slides.map((each, index) => play(piece, { transform: [`translate(${each.x}px, ${each.y}px)`, 'none'] }, { ...slide, composite: index === 0 ? 'replace' : 'add' }, each)),
            ...motion.colors.map((each, index) => play(piece, index === 0 ? { color: [each.from, each.to] } : { color: each.to, offset: 1 }, { ...fade, fill: 'both' }, each)),
            ...motion.entries.flatMap((entry) => poses(enter).map(({ frames, timing }) => play(piece, { ...frames, offset: 0 }, { ...timing, fill: 'backwards' }, entry))),
            ...leaves.flatMap(() => poses(exit).map(({ frames, timing }) => play(piece, { ...frames, offset: 1 }, { ...timing, fill: 'forwards' }, { startTime: now }))),
            ...leaves.filter(isApart).map(({ x, y }) => play(piece, { transform: ['none', `translate(${x}px, ${y}px)`] }, { ...slide, fill: 'forwards', composite: 'add' }, { startTime: now })),
        ];
        return { piece, ...subtract({ x: corner.left, y: corner.top }, layerCenter), isLeaving: exitOffset !== undefined, animations };
    });
    const pieces = [...remainingPieces, ...drawnPieces];
    pieces.forEach(({ piece, x, y }) => {
        piece.style.setProperty('inset', `${y}px auto auto ${x}px`);
    });
    session.layer.replaceChildren(...pieces.map(({ piece }) => piece));
    MutableRef.set(session.leavingPieces, [...remainingPieces, ...drawnPieces.filter(({ isLeaving }) => isLeaving)]);
    MutableRef.update(session.snapshot, (snapshot) => UndefinedOr.map(snapshot, (each) => ({ ...each, layout: new Layout({ ...next, moving: movingUnits.map(({ start, text, motion }) => ({ start, text, motion })) }) })));
    updateHighlight(
        session,
        movingUnits.flatMap((each) => Array.fromNullishOr(next.passage.rangeOf(each))),
    );
    session.clearAfter(session.layer.getAnimations({ subtree: true }));
};

const updateHighlight = ({ hidden, highlight }: Session, ranges: readonly StaticRange[]): void => {
    MutableRef.getAndSet(hidden, ranges).forEach((range) => {
        highlight.delete(range);
    });
    ranges.forEach((range) => {
        highlight.add(range);
    });
};

const clear = (session: Session): void => {
    session.layer.replaceChildren();
    session.layer.remove();
    updateHighlight(session, []);
    MutableRef.set(session.leavingPieces, []);
    MutableRef.update(session.snapshot, (snapshot) => UndefinedOr.map(snapshot, (each) => ({ ...each, layout: new Layout({ ...each.layout, moving: [] }) })));
};

const showPlainText = (session: Session): void => {
    clear(session);
    MutableRef.set(session.snapshot, undefined);
};

const watchOf = Function.memoize((document: Document) => {
    const sessions = new Map<Node, Session>();
    const highlight = new Highlight();
    const isLayer = (node: Node) => node instanceof Element && node.closest('[data-moving-text]') !== null;
    const observer = new MutationObserver((records) => {
        const touched = new Set(records.filter(({ type, target, addedNodes, removedNodes }) => !isLayer(target) && (type === 'characterData' || [...addedNodes, ...removedNodes].some((node) => !isLayer(node)))).flatMap(({ target }) => ancestorsOf(target)));
        const [moving, plain] = Array.partition(
            [...sessions.values()].filter(({ node }) => touched.has(node)),
            (session) => (isPlain(session) ? Result.fail(session) : Result.succeed(session)),
        );
        const readings = moving.flatMap((session) => Array.fromNullishOr(MutableRef.get(session.snapshot)).map((snapshot) => read(session, snapshot)));
        plain.forEach(showPlainText);
        readings.forEach(stage);
        readings.map(compose).forEach(draw);
    });
    const recheck = () => {
        [...sessions.values()]
            .filter(({ layer }) => layer.isConnected)
            .filter(isPlain)
            .forEach(showPlainText);
    };
    CSS.highlights.set('moving-text', highlight);
    document.addEventListener('selectionchange', recheck);
    matchMedia(FORCED_COLORS).addEventListener('change', recheck);
    return { sessions, observer, highlight };
});

const stream = (node: HTMLElement, args: typeof Args.Type, changes: Stream.Stream<typeof Args.Type> = Stream.succeed(args)): Stream.Stream<never> =>
    'highlights' in CSS
        ? Stream.callback<never>(
              Effect.fnUntraced(function* () {
                  const run = yield* FiberHandle.makeRuntime<never>();
                  const { sessions, observer, highlight } = watchOf(node.ownerDocument);
                  const session: Session = {
                      node,
                      layer: Object.assign(createSpan(), { ariaHidden: 'true', inert: true }),
                      options: MutableRef.make(args),
                      snapshot: MutableRef.make<Snapshot | undefined>(undefined),
                      leavingPieces: MutableRef.make<readonly (Point & { readonly piece: HTMLElement })[]>([]),
                      highlight,
                      hidden: MutableRef.make<readonly StaticRange[]>([]),
                      clearAfter: (animations) => {
                          run(
                              Effect.andThen(
                                  Effect.forEach(animations, ({ finished }) => Effect.exit(Effect.promise(() => finished)), { concurrency: 'unbounded', discard: true }),
                                  Effect.sync(() => {
                                      clear(session);
                                  }),
                              ),
                          );
                      },
                  };
                  node.toggleAttribute('data-text-transition', true);
                  session.layer.toggleAttribute('data-moving-text', true);
                  yield* Effect.acquireRelease(
                      Effect.sync(() => {
                          sessions.set(node, session);
                          observer.observe(node, { characterData: true, childList: true, subtree: true });
                      }),
                      () =>
                          Effect.sync(() => {
                              sessions.delete(node);
                              clear(session);
                          }),
                  );
                  yield* changes.pipe(
                      Stream.runForEach((next) => Effect.sync(() => MutableRef.set(session.options, next))),
                      Effect.forkScoped,
                  );
                  yield* Renderer.onFlush({
                      before: () => {
                          capture(session);
                      },
                  });
              }),
          )
        : Stream.empty;

const TextTransition = Object.assign(Mount.makeStream('TextTransition', { args: Args }, stream), { Args, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextTransition };
