// --- [OPERATIONS] ----------------------------------------------------------------------

const onModifierRelease = (target: GlobalEventHandlers, release: (controller: AbortController) => void, preventDefault?: (event: KeyboardEvent) => boolean): AbortController => {
    const controller = new AbortController();
    const hear = (event: KeyboardEvent | PointerEvent) => {
        const isKey = 'key' in event;
        (isKey && preventDefault?.(event) === true ? event : undefined)?.preventDefault();
        const atRest = !isKey && event.movementX === 0 && event.movementY === 0;
        (event.altKey || event.ctrlKey || event.metaKey || atRest ? undefined : release)?.(controller);
    };
    const options = { capture: true, signal: controller.signal };
    target.addEventListener('keyup', hear, options);
    target.addEventListener('pointermove', hear, options);
    return controller;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { onModifierRelease };
