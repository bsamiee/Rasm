import type { Schedule } from 'effect';
import type { Node } from '#/ast/node';
import type { Program } from '#/ast/program';

// --- [VALUES] --------------------------------------------------------------------------

const ENDLESS = new Set<string>(['cron', 'exponential', 'fibonacci', 'fixed', 'forever', 'identity', 'spaced', 'windowed'] satisfies readonly (keyof typeof Schedule)[]);
const KEEPS_END = new Set<string>(['addDelay', 'jittered', 'map', 'modifyDelay', 'passthrough', 'setInputType', 'tap'] satisfies readonly (keyof typeof Schedule)[]);
const FIRST = ['finite', 'unknown', 'ineffective', 'open'] as const;
const LAST = ['ineffective', 'open', 'unknown', 'finite'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type End = (typeof FIRST)[number];

// --- [OPERATIONS] ----------------------------------------------------------------------

const select = (order: readonly End[], ends: readonly End[]): End => order.find((end) => ends.includes(end)) ?? 'unknown';

const limitEnd = (program: Program, limit: Node): End => {
    const constant = limit === null ? { value: undefined } : program.value(limit);
    const literalEnd = typeof constant?.value === 'number' || typeof constant?.value === 'string' ? 'finite' : 'unknown';
    const end = constant !== undefined && constant.value === undefined ? 'open' : literalEnd;
    return program.isIndefinite(limit) ? 'ineffective' : end;
};

const recurrence = (program: Program, policy: Node): End => {
    const schedule = (node: Node): End =>
        program.fold<End>(node, 'Schedule', 'unknown', ({ name, subject, rest: [other] }, previous, again) => {
            const branches = () => program.literal(subject, 'ArrayExpression')?.elements.map(again) ?? [];
            const sequenceEnd = () => select(LAST, [previous(), again(other)]);
            const subjectEnd = () => limitEnd(program, subject);
            const finite = (): End => 'finite';
            const ends = {
                once: finite,
                duration: finite,
                recurs: subjectEnd,
                during: subjectEnd,
                min: () => select(LAST, branches()),
                max: () => select(FIRST, branches()),
                concat: sequenceEnd,
                concatResult: sequenceEnd,
                upTo: () => {
                    const cap = select(
                        FIRST,
                        ['times', 'duration'].map((field) => limitEnd(program, program.property(other, field))),
                    );
                    return select(FIRST, [previous(), cap === 'open' ? 'ineffective' : cap]);
                },
            } satisfies Partial<Record<keyof typeof Schedule, () => End>>;
            const read: Partial<Record<string, () => End>> = ends;
            const keepEnd = KEEPS_END.has(name) ? previous : undefined;
            return ENDLESS.has(name) ? 'open' : ((read[name] ?? keepEnd)?.() ?? 'unknown');
        });
    const options = program.literal(policy, 'ObjectExpression');
    const option = (name: string) => program.property(options, name);
    const isTested = option('while') !== null || option('until') !== null;
    return options === undefined ? schedule(policy) : select(FIRST, [option('schedule') === null ? 'open' : schedule(option('schedule')), limitEnd(program, option('times')), isTested ? 'unknown' : 'open']);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { recurrence };
