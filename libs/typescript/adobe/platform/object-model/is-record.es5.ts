// --- [OPERATIONS] ----------------------------------------------------------------------

const isRecord = (value: object): value is Readonly<Record<string, unknown>> => {
    try {
        const prototype: unknown = Object.prototype.toString.call(value) === '[object Object]' ? Object.getPrototypeOf(value) : false;
        return (prototype ?? Object.prototype) === Object.prototype || (typeof prototype === 'object' && Object.getPrototypeOf(prototype) === null);
    } catch {
        return false;
    }
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { isRecord };
