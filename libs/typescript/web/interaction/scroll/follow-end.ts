import { Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { HtmlMount } from 'effect/ui/html';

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
    const resizes = Stream.mergeAll([node, ...node.children].map(HtmlMount.size), { concurrency: 'unbounded' });
    return Stream.mergeAll<(state: ScrollState) => ScrollState, never, never>(
        [
            Stream.map(resizes, () => (state) => scrollTo(isFollowing(state) || distanceToEnd() < 1)),
            Stream.map(Stream.fromEventListener(node, 'scroll', { passive: true }), () => (state) => updateFollowing(state, isFollowing(state))),
            Stream.map(Stream.fromEventListener(node, 'scrollend', { passive: true }), () => (state) => updateFollowing(state, isFollowing(state) || isNear())),
            Stream.map(
                changes,
                ({ followsEnd }) =>
                    () =>
                        scrollTo(followsEnd),
            ),
        ],
        { concurrency: 'unbounded' },
    ).pipe(
        Stream.mapAccum(
            () => scrollTo(args.followsEnd || distanceToEnd() < 1),
            (state, transition) => {
                const next = transition(state);
                return [next, [next.followsEnd]];
            },
        ),
        Stream.changes,
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { FollowEnd };
