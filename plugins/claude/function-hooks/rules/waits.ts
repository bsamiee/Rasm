import type { Table, Verdict } from '@rasm/agent-policy/policy';
import type { Invocation } from '@rasm/shell/invocation';
import { Array, Effect, Option } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIXED = [':', 'true', 'false'];
const zeroDuration = /^(?:0+(?:\.0*)?|\.0+)[smhd]?$/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isReaped = (job: Invocation, invocations: readonly Invocation[]) => invocations.some((other) => other.start >= job.end && (other.runs('wait') || (other.runs('kill') && !other.has('-0'))));
const bracket = ({ node, text }: Invocation['words'][number]): readonly Verdict<'Shell'>[] => Option.toArray(Option.all([node, Option.filter(text, (pattern) => /^\w/u.test(pattern))])).map(([word, pattern]) => ({ edit: (editor) => [editor.replace(word, [`[${pattern.slice(0, 1)}]${pattern.slice(1)}`])] }));
const groupLoops = (invocations: readonly Invocation[]) =>
    Array.dedupeWith(
        invocations.flatMap(({ repeated }) => Option.toArray(repeated)),
        (left, right) => left.source === right.source && left.start === right.start,
    ).map((loop) => {
        const inside = invocations.filter(({ source, start, end }) => source === loop.source && start >= loop.start && end <= loop.end);
        const tested = inside.filter(({ repeated }) => Option.exists(repeated, ({ start, condition }) => start === loop.start && condition));
        return { inside, tested, subject: `loop on ${tested.map(({ label }) => label).join(' ')}`, body: inside.filter((invocation) => !tested.includes(invocation)), until: loop.source.slice(loop.start).startsWith('until') };
    });

// --- [RULES] ---------------------------------------------------------------------------

const waits: Table = {
    'job.detached': {
        action: 'Shell',
        decide: Effect.fnUntraced(function* (script, { shell }) {
            const listed = yield* script.invocations;
            const detached = script.tree.links
                .keys()
                .filter((node) => node.type === 'Stmt' && node.background)
                .toArray();
            const trailing = Array.dropWhile(script.syntax.stmts, ({ background }) => !background);
            const last = Option.filter(Array.last(trailing), () => trailing.length === detached.length && trailing.every(({ background }) => background));
            const wait = yield* Effect.transposeOption(Option.map(last, () => shell.script(script.dialect)`wait`));
            return Option.toArray(Array.findFirst(listed, (job) => job.background && !isReaped(job, listed))).flatMap((job): readonly Verdict<'Shell'>[] =>
                Option.match(Option.all([last, wait]), {
                    onNone: () => [{ subject: `${job.label} &`, deny: 'outlives the call', values: { instead: 'set run_in_background on the call, or wait for the job in the same script' } }],
                    onSome: ([stmt, command]) => [{ edit: (editor) => [editor.follow(stmt, ';', command)] }, { run: 'background', subject: `${job.label} &`, note: 'ran with wait in the background, which notifies when the job ends' }],
                }),
            );
        }),
    },
    'loop.endless': {
        action: 'Shell',
        decide: (_, { invocations }) =>
            groupLoops(invocations)
                .filter(
                    ({ tested, inside, until }) =>
                        Array.isReadonlyArrayNonEmpty(tested) && tested.every((invocation) => invocation.runs(...FIXED) && invocation.runs('false') === until && !Option.exists(invocation.stage, ({ index, count }) => index < count - 1)) && !inside.some((invocation) => invocation.runs('break', 'exit', 'return')),
                )
                .map(({ subject }) => ({ subject, deny: 'never ends: nothing changes its condition, no break or exit leaves it', values: { instead: 'wait on a real condition with Monitor `until <check>; do sleep <seconds>; done`' } })),
    },
    'loop.busy': {
        action: 'Shell',
        decide: (_, { invocations }) =>
            groupLoops(invocations)
                .filter(
                    ({ tested, inside, body, until }) =>
                        Array.isReadonlyArrayNonEmpty(tested) &&
                        !tested.every((invocation) => invocation.runs(...FIXED)) &&
                        (until || !tested.some((invocation) => invocation.runs('read'))) &&
                        body.every((invocation) => invocation.runs('echo', 'printf', ':', 'true')) &&
                        !inside.some((invocation) => (invocation.runs('sleep') && !invocation.operands.every(({ word }) => word.test(zeroDuration))) || invocation.runs('wait') || (invocation.runs('read') && invocation.has('-t'))),
                )
                .map(({ subject }) => ({ subject, deny: 'checks again at once and spins a core', values: { instead: 'put sleep <seconds> in its body, or wait with Monitor `until <check>; do sleep <seconds>; done`' } })),
    },
    'tail.follow': {
        program: 'tail',
        decide: Effect.fnUntraced(function* (tail, { script }) {
            const follows = tail.has('-f', '-F', '--follow') && !tail.has('--pid') && !(tail.background && isReaped(tail, yield* script.invocations));
            return follows ? [{ run: 'monitored', subject: 'tail -f', note: 'follows its file until killed, so it ran as a Monitor: each line arrives as a notice and its timeout ends it' }] : [];
        }),
    },
    'launchctl.submit': { program: 'launchctl', path: ['submit'], deny: 'starts a detached job that outlives the session', values: { instead: 'use run_in_background and TaskStop' } },
    'pgrep.self': { program: 'pgrep', decide: (pgrep) => (pgrep.has('-f', '--full') ? Array.take(pgrep.operands, 1).flatMap(({ word }) => bracket(word)) : []) },
    'ps.self': {
        program: 'grep',
        aliases: ['rg'],
        decide: (grep, { invocations }) => (invocations.some((other) => other.runs('ps') && other.feeds(grep)) && grep.flags.length === 0 && grep.operands.length === 1 ? grep.operands.flatMap(({ word }) => bracket(word)) : []),
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { waits };
