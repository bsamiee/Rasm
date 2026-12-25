import { Effect, MutableRef, Queue, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { scrollContainers } from '#/scroll/containers';

// --- [VALUES] --------------------------------------------------------------------------

const upwardKeys: ReadonlySet<string> = new Set(['ArrowUp', 'PageUp', 'Home']);

// --- [TYPES] ---------------------------------------------------------------------------

interface Place {
    readonly followsEnd: boolean;
    readonly top: number;
    readonly isReturning: boolean;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const scrollsUp = (event: WheelEvent | KeyboardEvent): boolean => !event.defaultPrevented && !event.ctrlKey && (event instanceof WheelEvent ? !event.shiftKey && event.deltaY < 0 : upwardKeys.has(event.key) || (event.shiftKey && event.key === ' '));

const findUpwardScroller = (event: Event): Element | undefined => {
    const [target] = event.composedPath();
    const isTyping = event instanceof KeyboardEvent && target instanceof Element && target.matches('select, :read-write');
    return target instanceof Element && !isTyping ? scrollContainers(target).find(({ element, free }) => free.y && element.scrollTop > 0)?.element : undefined;
};

const FollowEnd = Mount.makeStream('FollowEnd', { args: { followsEnd: Schema.Boolean } }, (node: HTMLElement, args, changes) => {
    const distanceToEnd = () => node.scrollHeight - node.clientHeight - node.scrollTop;
    const read = (last: Place): Place => {
        const isReturning = node.scrollTop - last.top >= 1;
        const isLeaving = last.top - node.scrollTop >= 1;
        const isAtEnd = distanceToEnd() < 1;
        const followsEnd = last.followsEnd ? isAtEnd || !isLeaving : (isAtEnd && isReturning) || node.scrollHeight <= node.clientHeight;
        return { followsEnd, top: node.scrollTop, isReturning };
    };
    return Stream.callback<boolean>(
        Effect.fnUntraced(function* (queue) {
            const signal = yield* Effect.abortSignal;
            const isTouched = MutableRef.make(false);
            const place = MutableRef.make<Place>({ followsEnd: args.followsEnd || distanceToEnd() < 1, top: 0, isReturning: false });
            const settle = (next: Place): void => {
                MutableRef.set(place, next);
                Queue.offerUnsafe(queue, next.followsEnd);
            };
            const goToEnd = (): void => {
                node.scrollTo({ top: node.scrollHeight, behavior: 'instant' });
                settle({ followsEnd: true, top: node.scrollTop, isReturning: false });
            };
            const measure = (): void => {
                const next = read(MutableRef.get(place));
                (next.followsEnd && distanceToEnd() >= 1 && !MutableRef.get(isTouched) ? goToEnd : () => settle(next))();
            };
            const leave = (event: WheelEvent | KeyboardEvent): void => {
                (scrollsUp(event) && findUpwardScroller(event) === node ? settle : undefined)?.({ ...MutableRef.get(place), followsEnd: false });
            };
            measure();
            const sizes = yield* Effect.acquireRelease(
                Effect.sync(() => new ResizeObserver(measure)),
                (observer) => Effect.sync(() => observer.disconnect()),
            );
            [node, ...node.children].forEach((element) => {
                sizes.observe(element);
            });
            node.ownerDocument.addEventListener('wheel', leave, { passive: true, signal });
            node.ownerDocument.addEventListener('keydown', leave, { signal });
            (['touchstart', 'touchend', 'touchcancel'] as const).forEach((type) => {
                node.addEventListener(
                    type,
                    ({ touches }) => {
                        MutableRef.set(isTouched, touches.length > 0);
                        measure();
                    },
                    { passive: true, signal },
                );
            });
            node.addEventListener(
                'scroll',
                () => {
                    const last = MutableRef.get(place);
                    settle(read(last));
                },
                { passive: true, signal },
            );
            node.addEventListener(
                'scrollend',
                () => {
                    const isNearEnd = distanceToEnd() <= Math.max(1, Number.parseFloat(getComputedStyle(node).lineHeight) || 0);
                    (MutableRef.get(place).isReturning && isNearEnd ? goToEnd : undefined)?.();
                },
                { passive: true, signal },
            );
            yield* changes.pipe(
                Stream.drop(1),
                Stream.runForEach(({ followsEnd }) =>
                    Effect.sync(() => {
                        const last = MutableRef.get(place);
                        const change = followsEnd ? goToEnd : () => settle({ ...last, followsEnd });
                        (followsEnd === last.followsEnd ? undefined : change)?.();
                    }),
                ),
                Effect.forkScoped({ startImmediately: true }),
            );
        }),
    ).pipe(Stream.changes);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { FollowEnd };
