import { Effect } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const nextFrame = Effect.callback<void>((resume) => {
    const handle = request(() => resume(Effect.void));
    return Effect.sync(() => cancel(handle));
});

const request = requestAnimationFrame.bind(globalThis);
const cancel = cancelAnimationFrame.bind(globalThis);

// --- [EXPORTS] -------------------------------------------------------------------------

export { nextFrame };
