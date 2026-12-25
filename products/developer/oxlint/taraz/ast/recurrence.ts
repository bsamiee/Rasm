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

const bound = (program: Program, limit: Node): End => {
    const known = limit === null ? { value: undefined } : program.value(limit);
    const measured = typeof known?.value === 'number' || typeof known?.value === 'string' ? 'finite' : 'unknown';
    const end = known !== undefined && known.value === undefined ? 'open' : measured;
    return program.isIndefinite(limit) ? 'ineffective' : end;
};

const recurrence = (program: Program, policy: Node): End => {
    const schedule = (node: Node): End =>
        program.fold<End>(node, 'Schedule', 'unknown', ({ name, subject, rest: [other] }, previous, again) => {
            const branches = () => program.literal(subject, 'ArrayExpression')?.elements.map(again) ?? [];
            const joined = () => select(LAST, [previous(), again(other)]);
            const measured = () => bound(program, subject);
            const finite = (): End => 'finite';
            const ends = {
                once: finite,
                duration: finite,
                recurs: measured,
                during: measured,
                min: () => select(LAST, branches()),
                max: () => select(FIRST, branches()),
                concat: joined,
                concatResult: joined,
                upTo: () => {
                    const cap = select(
                        FIRST,
                        ['times', 'duration'].map((field) => bound(program, program.property(other, field))),
                    );
                    return select(FIRST, [previous(), cap === 'open' ? 'ineffective' : cap]);
                },
            } satisfies Partial<Record<keyof typeof Schedule, () => End>>;
            const read: Partial<Record<string, () => End>> = ends;
            const carried = KEEPS_END.has(name) ? previous : undefined;
            return ENDLESS.has(name) ? 'open' : ((read[name] ?? carried)?.() ?? 'unknown');
        });
    const options = program.literal(policy, 'ObjectExpression');
    const given = (name: string) => program.property(options, name);
    const isTested = given('while') !== null || given('until') !== null;
    return options === undefined ? schedule(policy) : select(FIRST, [given('schedule') === null ? 'open' : schedule(given('schedule')), bound(program, given('times')), isTested ? 'unknown' : 'open']);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { recurrence };
