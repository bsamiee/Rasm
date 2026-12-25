import { Effect, Function, MutableRef, Queue, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';

// --- [TYPES] ---------------------------------------------------------------------------

interface ScrollState {
    readonly followsEnd: boolean;
    readonly top: number;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const FollowEnd = Mount.makeStream('FollowEnd', { args: { followsEnd: Schema.Boolean } }, (node: HTMLElement, args, changes) => {
    const distanceToEnd = () => node.scrollHeight - node.clientHeight - node.scrollTop;
    const isNear = () => distanceToEnd() <= Math.max(1, Number.parseFloat(getComputedStyle(node).lineHeight) || 0);
    const scrollTo = (followsEnd: boolean): ScrollState => {
        node.scrollTo({ top: followsEnd ? node.scrollHeight : node.scrollTop, behavior: 'instant' });
        return { followsEnd, top: node.scrollTop };
    };
    const isFollowing = ({ followsEnd, top }: ScrollState) => followsEnd && (node.scrollTop >= top - 1 || distanceToEnd() <= 1);
    const updateFollowing = (state: ScrollState, followsEnd: boolean): ScrollState => ({ followsEnd, top: isFollowing(state) ? node.scrollTop : state.top });
    return Stream.callback<boolean>(
        Effect.fnUntraced(function* (queue) {
            const signal = yield* Effect.abortSignal;
            const state = MutableRef.make(scrollTo(args.followsEnd || distanceToEnd() < 1));
            const report = (next: ScrollState) => {
                MutableRef.set(state, next);
                Queue.offerUnsafe(queue, next.followsEnd);
            };
            const followScroll = (hasArrived: () => boolean) => {
                const last = MutableRef.get(state);
                report(updateFollowing(last, isFollowing(last) || hasArrived()));
            };
            const sizes = yield* Effect.acquireRelease(
                Effect.sync(() => new ResizeObserver(() => report(scrollTo(isFollowing(MutableRef.get(state)) || distanceToEnd() < 1)))),
                (observer) => Effect.sync(() => observer.disconnect()),
            );
            [node, ...node.children].forEach((element) => {
                sizes.observe(element);
            });
            node.addEventListener('scroll', () => followScroll(Function.constFalse), { passive: true, signal });
            node.addEventListener('scrollend', () => followScroll(isNear), { passive: true, signal });
            report(MutableRef.get(state));
            yield* changes.pipe(
                Stream.drop(1),
                Stream.runForEach(({ followsEnd }) => Effect.sync(() => report(scrollTo(followsEnd)))),
                Effect.forkScoped({ startImmediately: true }),
            );
        }),
    ).pipe(Stream.changes);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { FollowEnd };
