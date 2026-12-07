// --- [OPERATIONS] ----------------------------------------------------------------------

const load = () => import('#/runtime');
const slot = [].map(load);

const start = () => {
    const active = load();
    slot[0] = active;
    active.catch(() => {
        slot.length = 0;
    });
    return active;
};

const init = () => slot.at(0) ?? start();

// --- [EXPORTS] -------------------------------------------------------------------------

export { init };
