// --- [OPERATIONS] ----------------------------------------------------------------------

const isVirtualPress = ({ width, height, pressure, detail, pointerType, buttons }: PointerEvent): boolean => {
    const onAndroid = /Android/v.test(navigator.userAgent);
    const weightless = pressure === 0 && detail === 0;
    const asMouse = pointerType === 'mouse' && width === 1 && height === 1 && (onAndroid || buttons === 0);
    const asTouch = pointerType === 'touch' && width < 1 && height < 1;
    return (width === 0 && height === 0 && !onAndroid) || (weightless && (asMouse || asTouch));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { isVirtualPress };
