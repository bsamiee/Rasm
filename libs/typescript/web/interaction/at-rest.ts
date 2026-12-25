// --- [OPERATIONS] ----------------------------------------------------------------------

const atRest = <A>(root: Element, read: () => A): A => {
    const running = root.getAnimations({ subtree: true }).flatMap((animation) => {
        const { currentTime, effect } = animation;
        const end = effect?.getComputedTiming().endTime;
        return typeof currentTime === 'number' && typeof end === 'number' && Number.isFinite(end) && currentTime < end ? [{ animation, currentTime, end }] : [];
    });
    const seek = (to: 'end' | 'currentTime') => {
        running.forEach((held) => {
            Object.assign(held.animation, { currentTime: held[to] });
        });
    };
    seek('end');
    const found = read();
    seek('currentTime');
    return found;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { atRest };
