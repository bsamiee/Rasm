// --- [OPERATIONS] ----------------------------------------------------------------------

const readFinalLayout = <A>(root: Element, read: () => A): A => {
    const runningAnimations = root.getAnimations({ subtree: true }).flatMap((animation) => {
        const { currentTime, effect } = animation;
        const end = effect?.getComputedTiming().endTime;
        return typeof currentTime === 'number' && typeof end === 'number' && Number.isFinite(end) && currentTime < end ? [{ animation, currentTime, end }] : [];
    });
    const seek = (to: 'end' | 'currentTime') => {
        runningAnimations.forEach((running) => {
            Object.assign(running.animation, { currentTime: running[to] });
        });
    };
    seek('end');
    const layout = read();
    seek('currentTime');
    return layout;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { readFinalLayout };
