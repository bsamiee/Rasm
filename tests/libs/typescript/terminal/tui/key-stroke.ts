// --- [OPERATIONS] ----------------------------------------------------------------------

const keyStroke = (key: string) => {
    const [name = key, ...modifiers] = key.split('+').toReversed();
    return { name, modifiers: { ctrl: modifiers.includes('ctrl'), shift: modifiers.includes('shift'), meta: modifiers.includes('alt') } };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { keyStroke };
