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

type Moment = { readonly since: number };

type Motion = { readonly slides: readonly (Moment & Point)[]; readonly rolls: readonly (Moment & { readonly steps: number })[]; readonly entries: readonly Moment[]; readonly colors: readonly (Moment & { readonly from: string; readonly to: string })[] };

type Word = Span & { readonly rect: DOMRect };

type Line = Span & { readonly words: Array.NonEmptyReadonlyArray<Word> };

type Placed = Span & { readonly rect: DOMRect; readonly line: Line; readonly color: string; readonly faces: number; readonly motion: Motion; readonly drift: Point | undefined };

type Held = { readonly layout: Layout; readonly screen: DOMRect; readonly origin: DOMRect };

type Session = {
    readonly node: HTMLElement;
    readonly layer: HTMLElement;
    readonly options: MutableRef.MutableRef<typeof Args.Type>;
    readonly held: MutableRef.MutableRef<Held | undefined>;
    readonly leaving: MutableRef.MutableRef<readonly (Point & { readonly piece: HTMLElement })[]>;
    readonly highlight: Highlight;
    readonly hidden: MutableRef.MutableRef<readonly StaticRange[]>;
    readonly finish: (animations: readonly Animation[]) => void;
};

class Passage extends Data.Class<{ readonly slices: readonly Slice[] }> {
    readonly #owners = this.slices.flatMap(({ text }, at) => Array.makeBy(text.length, () => at));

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
        return { element: span(...assemble(slices)), passage: new Passage({ slices }) };
    }
}

class Layout extends Data.Class<{ readonly segmentation: TextSegmentation; readonly passage: Passage; readonly words: ReadonlyMap<number, Word>; readonly lines: readonly Line[]; readonly screen: DOMRect; readonly box: DOMRect; readonly moving: readonly (Span & { readonly motion: Motion })[] }> {
    readonly #lines = new Map(this.lines.flatMap((line) => line.words.map(({ start }) => [start, line] as const)));

    readonly #motions = new Map(this.moving.flatMap(({ start, text, motion }) => Array.makeBy(text.length, (at) => [start + at, motion] as const)));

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

const middle = ({ left, top, width, height }: DOMRect): Point => ({ x: left + width / 2, y: top + height / 2 });

const offset = (from: Point, to: Point): Point => ({ x: from.x - to.x, y: from.y - to.y });

const moved = ({ x, y, width, height }: DOMRect, by: Point) => new DOMRect(x + by.x, y + by.y, width, height);

const spread = (rects: readonly DOMRect[]) => {
    const left = Number.ReducerMin.combineAll(rects.map((rect) => rect.left));
    const top = Number.ReducerMin.combineAll(rects.map((rect) => rect.top));
    return new DOMRect(left, top, Number.ReducerMax.combineAll(rects.map(({ right }) => right)) - left, Number.ReducerMax.combineAll(rects.map(({ bottom }) => bottom)) - top);
};

const isApart = ({ x, y }: Point) => Math.max(Math.abs(x), Math.abs(y)) * devicePixelRatio >= WHOLE_PIXEL;

const isMeeting = (left: DOMRect, right: DOMRect) => left.left < right.right && right.left < left.right && left.top < right.bottom && right.top < left.bottom;

const ancestorsOf = (node: Node): readonly Element[] => Array.unfold(node instanceof Element ? node : node.parentElement, (each) => Option.map(Option.fromNullishOr(each), (element) => [element, element.parentElement]));

const windowOf = ({ defaultView }: Document): DOMRect => {
    const { innerWidth, innerHeight } = defaultView ?? globalThis;
    return new DOMRect(0, 0, innerWidth, innerHeight);
};

const planeOf = (node: HTMLElement): { readonly place: Place; readonly view: DOMRect } => {
    const { p1, p2, p3, p4 } = DOMQuad.fromRect(windowOf(node.ownerDocument));
    const back = new CoordinateSpace(node).fromClient();
    const { a, b, c, d } = back.inverse();
    const share = Math.abs(a * d) - Math.abs(b * c);
    return {
        view: new DOMQuad(back.transformPoint(p1), back.transformPoint(p2), back.transformPoint(p3), back.transformPoint(p4)).getBounds(),
        place: (rect) => {
            const { x, y } = back.transformPoint(middle(rect));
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
        return rect !== undefined && !isApart(offset(middle(rect), middle(last.rect)));
    };
    const resting = new Map((previous?.lines ?? []).filter(isResting).flatMap((line) => line.words.map((word) => [word.start, word])));
    const words = segmentation.words
        .filter(({ kind }) => isHorizontal && kind !== 'space')
        .flatMap(({ start, text: word }) => {
            const held = resting.get(start);
            return held?.text === word ? [held] : Array.fromNullishOr(passage.rectOf({ start, text: word }, place)).map((rect) => ({ start, text: word, rect }));
        });
    const rows = Array.match(words, { onEmpty: () => [], onNonEmpty: Array.groupWith((left, right) => middle(right.rect).y > left.rect.top && middle(right.rect).y < left.rect.bottom) });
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
    return matchMedia(FORCED_COLORS).matches || !isMeeting(node.getBoundingClientRect(), windowOf(node.ownerDocument)) || (selection !== null && !selection.isCollapsed && selection.getRangeAt(0).intersectsNode(node));
};

const remember = (session: Session): void => {
    const screen = session.node.getBoundingClientRect();
    MutableRef.update(session.held, (held) => (isPlain(session) ? undefined : { screen, origin: session.layer.getBoundingClientRect(), layout: held?.layout.screen.width === screen.width && held.layout.screen.height === screen.height ? held.layout : layoutOf(session, held?.layout) }));
};

// --- [DRAWING]

const span = (...children: readonly Node[]) => {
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

const play = (element: Element, frames: PropertyIndexedKeyframes, timing: KeyframeAnimationOptions, { since }: Moment): Animation => Object.assign(element.animate(frames, timing), { startTime: since });

const wheelOf = ({ text, rect, motion: { rolls }, faces, drift }: Placed, timing: KeyframeAnimationOptions) => {
    const face = globalThis.Number(Digits.fold(text));
    const zero = (text.codePointAt(0) ?? 0) - face;
    const goal = drift === undefined ? face : 0;
    const reach = (sign: number) => 1 + Number.sumAll(rolls.map(({ steps }) => Math.max(0, steps * sign)));
    const strip = span(
        ...Array.range(-reach(1), reach(-1)).map((at) => {
            const drawn = span(document.createTextNode(String.fromCodePoint(zero + Number.remainder(Number.remainder(goal + at, faces) + faces, faces))));
            drawn.style.setProperty('inset-block-start', `${at * rect.height}px`);
            return drawn;
        }),
    );
    const wheel = span(strip);
    wheel.toggleAttribute('data-wheel', true);
    Object.assign(wheel.style, { inlineSize: `${rect.width}px`, blockSize: `${rect.height}px`, lineHeight: `${rect.height}px` });
    rolls.forEach((roll, at) => {
        play(strip, { transform: [`translateY(${roll.steps * rect.height}px)`, 'none'] }, { ...timing, composite: at === 0 ? 'replace' : 'add' }, roll);
    });
    return wheel;
};

const cutOut = (rect: DOMRect, crowd: readonly DOMRect[], { element, box }: { readonly element: HTMLElement; readonly box: DOMRect }) => {
    const center = middle(rect).x;
    const room = (gaps: readonly number[]) => Number.ReducerMin.combineAll([rect.height, ...gaps]) / 2;
    const left = rect.left - box.left - room(crowd.filter((other) => middle(other).x < center).map((other) => rect.left - other.right));
    const right = box.right - rect.right - room(crowd.filter((other) => middle(other).x > center).map((other) => other.left - rect.right));
    const view = document.importNode(element, true);
    view.style.setProperty('clip-path', `inset(-100% ${right}px -100% ${left}px)`);
    return view;
};

// --- [CHANGING]

const read = (session: Session, held: Held) => {
    const { node } = session;
    const { transition = 'spatial', enter = {}, exit = enter, ...matching } = MutableRef.get(session.options);
    const style = getComputedStyle(node);
    const travels = MotionToken.hasTravel(node);
    const before = held.layout;
    const plane = planeOf(node);
    const { place, view } = plane;
    const next = layoutOf(session, before, plane);
    const carry = offset(middle(place(held.screen)), middle(before.box));
    const reach = Number.ReducerMax.combineAll([...before.lines, ...next.lines].map(({ text }) => text.length));
    const { after, left } = before.segmentation.match(next.segmentation, { ...matching, ...(!travels && { numerals: 'text' }), reach });
    const units = after.flatMap(({ from, ...unit }) => {
        const line = next.lineAt(unit);
        const rect = next.wordAt(unit) ?? next.passage.rectOf(unit, place);
        const source = Option.getOrUndefined(from);
        const color = next.passage.colorOf(unit);
        const stood = UndefinedOr.map(source, (each) => before.wordAt(each));
        const isStill = source !== undefined && stood !== undefined && rect !== undefined && unit.steps === 0 && before.motionAt(source) === RESTING && before.passage.colorOf(source) === color && !isApart(offset(middle(moved(stood, carry)), middle(rect)));
        return line === undefined || rect === undefined ? [] : [{ ...unit, line, rect, color, source, isStill }];
    });
    const wasSeen = (source: Span) => before.motionAt(source) !== RESTING || Array.fromNullishOr(before.wordAt(source) ?? before.lineAt(source)?.words[0].rect).some((rect) => isMeeting(moved(rect, carry), view));
    const seen = units.filter(({ isStill, rect, source }) => !isStill && (isMeeting(rect, view) || Array.fromNullishOr(source).some(wasSeen)));
    return {
        session,
        before,
        next,
        place,
        carry,
        units,
        left,
        origin: place(held.origin),
        poses: { enter, exit, direction: style.direction === 'rtl' ? -1 : 1 },
        pace: {
            now: globalThis.Number(document.timeline.currentTime),
            travels,
            slide: MotionToken.timing(node, transition),
            fade: MotionToken.timing(node, 'effects'),
            leave: MotionToken.timing(node, 'effects-fast'),
            stagger: node.matches('[data-stagger]') ? globalThis.Number.parseFloat(style.getPropertyValue('--stagger-interval') || style.getPropertyValue('--motion-stagger') || '0') * 1000 : 0,
        },
        olds: before.copies([...left.filter(wasSeen), ...seen.flatMap(({ source }) => Array.fromNullishOr(source).filter((each) => before.wordAt(each) === undefined))]),
        news: next.copies(seen),
    };
};

const stage = ({ session: { node, layer }, olds, news }: ReturnType<typeof read>): void => {
    layer.append(...[...olds.values(), ...news.values()].map(({ element }) => element));
    node.append(layer);
};

const isNear = Array.makeEquivalence<Moment & Point>((left, right) => left.since === right.since && Math.abs(left.x - right.x) <= WHOLE_PIXEL && Math.abs(left.y - right.y) <= WHOLE_PIXEL);

const isSame = Array.makeEquivalence<Moment & { readonly from?: string }>((left, right) => left.since === right.since && left.from === right.from);

const isJoined = (left: Placed, right: Placed) =>
    left.line === right.line &&
    left.color === right.color &&
    left.motion.rolls.length + right.motion.rolls.length === 0 &&
    isSame(left.motion.entries, right.motion.entries) &&
    isSame(left.motion.colors, right.motion.colors) &&
    isNear([...left.motion.slides, { ...(left.drift ?? STILL), since: 0 }], [...right.motion.slides, { ...(right.drift ?? STILL), since: 0 }]);

const nearest = <A extends { readonly at: Span; readonly line: Line | undefined }>(all: readonly A[], { start }: Span, line: Line, first: 'earlier' | 'later'): A | undefined => {
    const near = all.filter((each) => each.line === line);
    const sides = { earlier: near.findLast(({ at }) => at.start < start), later: near.find(({ at }) => at.start > start) };
    return sides[first] ?? sides.earlier ?? sides.later;
};

const compose = ({ session, before, next, place, carry, units, left, origin, poses, pace, olds, news }: ReturnType<typeof read>) => {
    const { now, slide, fade, leave, travels, stagger } = pace;
    const home = middle(place(session.layer.getBoundingClientRect()));
    const settled = (copies: typeof olds, by: Point) =>
        new Map(
            Iterable.map(copies, ([line, { element, passage }]) => {
                const shift = UndefinedOr.match(passage.rectOf(line.words[0], place), { onUndefined: () => by, onDefined: (drawn) => offset(middle(moved(line.words[0].rect, by)), middle(drawn)) });
                return [line, { element, passage, shift, box: moved(place(element.getBoundingClientRect()), shift) }] as const;
            }),
        );
    const was = settled(olds, carry);
    const is = settled(news, STILL);
    const rectBefore = (each: Span) => {
        const copy = UndefinedOr.map(before.lineAt(each), (line) => was.get(line));
        const letter = copy?.passage.rectOf(each, place);
        return UndefinedOr.map(before.wordAt(each), (word) => moved(word, carry)) ?? (copy !== undefined && letter !== undefined ? moved(letter, copy.shift) : undefined);
    };
    const live = <A extends Moment>(all: readonly A[], duration: number) => all.filter(({ since }) => now < since + duration);
    const carried = ({ slides, rolls, entries, colors }: Motion): Motion => ({ slides: live(slides, slide.duration), rolls: live(rolls, slide.duration), entries: live(entries, Math.max(slide.duration, fade.duration)), colors: live(colors, fade.duration) });
    const kept = units.flatMap(({ source, ...unit }) => {
        const from = unit.isStill ? unit.rect : UndefinedOr.map(source, rectBefore);
        return source === undefined || from === undefined ? [] : [{ ...unit, source, from, by: unit.isStill ? STILL : offset(middle(from), middle(unit.rect)) }];
    });
    const motions = new Map(
        kept.map(({ start, steps, color, source, by, isStill }): readonly [number, Motion] => {
            const { slides, rolls, entries, colors } = isStill ? RESTING : carried(before.motionAt(source));
            const from = before.passage.colorOf(source);
            return [start, isStill ? RESTING : { slides: travels && isApart(by) ? [...slides, { ...by, since: now }] : slides, rolls: steps === 0 ? rolls : [...rolls, { steps, since: now }], entries, colors: from === color ? colors : [...colors, { from, to: color, since: now }] }];
        }),
    );
    const arrivals = units.filter(({ start, line }) => is.has(line) && !motions.has(start));
    const begin = now + (left.length === 0 ? 0 : leave.duration);
    const step = Math.min(stagger, slide.duration / Math.max(1, arrivals.length - 1));
    const entered = new Map(arrivals.map(({ start }, at) => [start, { since: begin + at * step }]));
    const anchors = kept.map((unit) => ({ at: unit, line: unit.line }));
    const present = units.map(({ source: _, isStill: __, steps, ...unit }): Placed => ({
        ...unit,
        drift: undefined,
        motion: motions.get(unit.start) ?? { slides: UndefinedOr.map(nearest(anchors, unit, unit.line, 'earlier'), ({ at }) => motions.get(at.start))?.slides ?? [], rolls: steps === 0 ? [] : [{ steps, since: now }], entries: Array.fromNullishOr(entered.get(unit.start)), colors: [] },
    }));
    const sources = kept.flatMap(({ source, from, by }) => Array.fromNullishOr(before.lineAt(source)).map((line) => ({ at: source, line, rect: from, by })));
    const gone = left.flatMap(({ steps, ...unit }): readonly Placed[] => {
        const rect = rectBefore(unit);
        const line = before.lineAt(unit);
        const { slides, rolls, entries } = carried(before.motionAt(unit));
        return rect === undefined || line === undefined
            ? []
            : [{ ...unit, rect, line, color: before.passage.colorOf(unit), drift: travels ? offset(STILL, nearest(sources, unit, line, 'later')?.by ?? STILL) : STILL, motion: { slides, rolls: steps === 0 ? rolls : [...rolls, { steps, since: now }], entries, colors: [] } }];
    });
    const shown = present.filter(({ line, motion: { slides, rolls, entries, colors } }) => is.has(line) && slides.length + rolls.length + entries.length + colors.length > 0);
    const runsOf = (pieces: readonly Placed[], all: readonly { readonly line: Line; readonly rect: DOMRect }[], copies: typeof was) => {
        const lines = Map.groupBy(all, ({ line }) => line);
        return Array.match(pieces, { onEmpty: () => [], onNonEmpty: Array.groupWith(isJoined) })
            .flatMap((run) => {
                const own = new Set(run.map(({ rect }) => rect));
                const crowd = (lines.get(run[0].line) ?? []).map(({ rect }) => rect).filter((rect) => !own.has(rect));
                const whole = spread([...own]);
                const isCrossed = crowd.some((rect) => middle(rect).x > whole.left && middle(rect).x < whole.right);
                return isCrossed ? run.map((each) => ({ placed: each, rect: each.rect, crowd: [...crowd, ...own].filter((rect) => rect !== each.rect) })) : [{ placed: run[0], rect: whole, crowd }];
            })
            .flatMap((run) => Array.fromNullishOr(copies.get(run.placed.line)).map((copy) => ({ ...run, copy })));
    };
    const drag = offset(middle(origin), home);
    const stays = MutableRef.get(session.leaving).filter(({ piece }) => piece.getAnimations().some(({ playState }) => playState === 'running' || playState === 'paused'));
    return { session, next, home, pace, poses, shown, runs: [...runsOf(shown, present, is), ...runsOf(gone, [...sources, ...gone], was)], stays: stays.map(({ piece, x, y }) => ({ piece, x: x + drag.x, y: y + drag.y })) };
};

const draw = ({ session, next, home, pace: { now, slide, fade, leave, travels }, poses: { enter, exit, direction }, shown, runs, stays }: ReturnType<typeof compose>): void => {
    const drawn = runs.map(({ placed, rect, crowd, copy }) => {
        const { motion, color, drift } = placed;
        const isWheel = motion.rolls.length > 0;
        const corner = isWheel ? rect : copy.box;
        const piece = span(...(isWheel ? assemble(next.passage.slicesOf(placed).map(({ path }) => ({ path, node: wheelOf(placed, slide) }))) : [cutOut(rect, crowd, copy)]));
        const center = middle(rect);
        Object.assign(piece.style, { color, transformOrigin: `${center.x - corner.left}px ${center.y - corner.top}px` });
        const poses = ({ opacity = 0, filter = 'none', x = '0px', y = '0px', scale = 1, rotate = '0deg' }: typeof Presence.Keyframe.Type) => [
            { frames: { opacity, filter }, timing: drift === undefined ? fade : leave },
            ...(travels && !isWheel ? [{ frames: { translate: `calc(${x} * ${direction}) ${y}`, scale, rotate }, timing: slide }] : []),
        ];
        const leaves = Array.fromNullishOr(drift);
        const animations = [
            ...motion.slides.map((each, at) => play(piece, { transform: [`translate(${each.x}px, ${each.y}px)`, 'none'] }, { ...slide, composite: at === 0 ? 'replace' : 'add' }, each)),
            ...motion.colors.map((each, at) => play(piece, at === 0 ? { color: [each.from, each.to] } : { color: each.to, offset: 1 }, { ...fade, fill: 'both' }, each)),
            ...motion.entries.flatMap((entry) => poses(enter).map(({ frames, timing }) => play(piece, { ...frames, offset: 0 }, { ...timing, fill: 'backwards' }, entry))),
            ...leaves.flatMap(() => poses(exit).map(({ frames, timing }) => play(piece, { ...frames, offset: 1 }, { ...timing, fill: 'forwards' }, { since: now }))),
            ...leaves.filter(isApart).map(({ x, y }) => play(piece, { transform: ['none', `translate(${x}px, ${y}px)`] }, { ...slide, fill: 'forwards', composite: 'add' }, { since: now })),
        ];
        return { piece, ...offset({ x: corner.left, y: corner.top }, home), isLeaving: drift !== undefined, animations };
    });
    const placed = [...stays, ...drawn];
    placed.forEach(({ piece, x, y }) => {
        piece.style.setProperty('inset', `${y}px auto auto ${x}px`);
    });
    session.layer.replaceChildren(...placed.map(({ piece }) => piece));
    MutableRef.set(session.leaving, [...stays, ...drawn.filter(({ isLeaving }) => isLeaving)]);
    MutableRef.update(session.held, (held) => UndefinedOr.map(held, (each) => ({ ...each, layout: new Layout({ ...next, moving: shown.map(({ start, text, motion }) => ({ start, text, motion })) }) })));
    hide(
        session,
        shown.flatMap((each) => Array.fromNullishOr(next.passage.rangeOf(each))),
    );
    session.finish(session.layer.getAnimations({ subtree: true }));
};

const hide = ({ hidden, highlight }: Session, ranges: readonly StaticRange[]): void => {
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
    hide(session, []);
    MutableRef.set(session.leaving, []);
    MutableRef.update(session.held, (held) => UndefinedOr.map(held, (each) => ({ ...each, layout: new Layout({ ...each.layout, moving: [] }) })));
};

const settle = (session: Session): void => {
    clear(session);
    MutableRef.set(session.held, undefined);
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
        const readings = moving.flatMap((session) => Array.fromNullishOr(MutableRef.get(session.held)).map((held) => read(session, held)));
        plain.forEach(settle);
        readings.forEach(stage);
        readings.map(compose).forEach(draw);
    });
    const recheck = () => {
        [...sessions.values()]
            .filter(({ layer }) => layer.isConnected)
            .filter(isPlain)
            .forEach(settle);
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
                      layer: Object.assign(span(), { ariaHidden: 'true', inert: true }),
                      options: MutableRef.make(args),
                      held: MutableRef.make<Held | undefined>(undefined),
                      leaving: MutableRef.make<readonly (Point & { readonly piece: HTMLElement })[]>([]),
                      highlight,
                      hidden: MutableRef.make<readonly StaticRange[]>([]),
                      finish: (animations) => {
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
                          remember(session);
                      },
                  });
              }),
          )
        : Stream.empty;

const TextTransition = Object.assign(Mount.makeStream('TextTransition', { args: Args }, stream), { Args, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextTransition };
