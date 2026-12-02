// --- [TYPES] ---------------------------------------------------------------------------

interface Step {
    readonly separator: '/' | '//';
    readonly kind: string;
    readonly selector?: { readonly _tag: 'Index'; readonly index: number } | { readonly _tag: 'Key'; readonly key: string; readonly value: number | string };
}
interface Specifier {
    readonly steps: readonly Step[];
    readonly end?: readonly [Step, ...Step[]];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const RANGE = ' to ';

// --- [OPERATIONS] ----------------------------------------------------------------------

const quote = (text: string) => `"${text.replace(/["\\]/g, (character) => `\\${character}`)}"`;
const unquote = (text: string) => text.replace(/\\(?:u([\dA-Fa-f]{4})|([\s\S]))/g, (_, code?: string, character?: string) => (code === undefined ? String(character) : String.fromCharCode(parseInt(code, 16))));
const formatSteps = (steps: Specifier['steps']): string =>
    steps.map(({ separator, kind, selector }) => `${separator}${kind}${selector === undefined ? '' : selector._tag === 'Index' ? `[${selector.index}]` : `[@${selector.key}=${typeof selector.value === 'number' ? selector.value : quote(selector.value)}]`}`).join('') || '/';
const format = ({ steps, end }: Specifier): string => (end === undefined ? formatSteps(steps) : `(${formatSteps(steps)}${RANGE}${formatSteps(end)})`);
const parseSteps = (text: string, from: number) => {
    const pattern = /(\/\/?)(@?[A-Za-z][\w-]*)(?:\[(?:(-?\d+)|@([^="\]]+)=(?:(-?\d+)|"((?:[^"\\]|\\[\s\S])*(?:"[^"\]]*"(?:[^"\\]|\\[\s\S])*)*)"))\])?/g;
    const steps: Step[] = [];
    let at = from;
    pattern.lastIndex = from;
    for (let found = pattern.exec(text); found?.index === at; found = pattern.exec(text)) {
        const [, separator, kind = '', index, key, number, value = ''] = found;
        const selector = index === undefined ? (key === undefined ? undefined : ({ _tag: 'Key', key, value: number === undefined ? unquote(value) : Number(number) } as const)) : ({ _tag: 'Index', index: Number(index) } as const);
        steps.push({ separator: separator === '//' ? '//' : '/', kind, ...(selector === undefined ? {} : { selector }) });
        at = pattern.lastIndex;
    }
    return { steps, at };
};
const isNonEmpty = (steps: readonly Step[]): steps is readonly [Step, ...Step[]] => steps.length > 0;
const parse = (text: string): Specifier | undefined => {
    const ranged = text.charAt(0) === '(';
    const start = parseSteps(text, ranged ? 1 : 0);
    const end = ranged && text.slice(start.at, start.at + RANGE.length) === RANGE ? parseSteps(text, start.at + RANGE.length) : undefined;
    if (!ranged) {
        return text === '/' || start.at === text.length ? { steps: start.steps } : undefined;
    }
    return end?.at === text.length - 1 && text.charAt(end.at) === ')' && isNonEmpty(start.steps) && isNonEmpty(end.steps) ? { steps: start.steps, end: end.steps } : undefined;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { format, parse, type Specifier, type Step };
