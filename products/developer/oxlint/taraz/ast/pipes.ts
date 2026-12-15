import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members, type Selector } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [TYPES] ---------------------------------------------------------------------------

type Step = { readonly node: ESTree.Node; readonly callee: ESTree.Node; readonly subject: ESTree.Node | undefined; readonly rest: readonly ESTree.Node[] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const TIMEOUTS = new Set(['timeout', 'timeoutOption', 'timeoutOrElse']);
const RUNNERS = { Effect: /^run(?:Callback|Fork|(?:Promise|Sync)(?:Exit)?)(?:With)?$/v };
const RACES = { Effect: ['race', 'raceFirst'] };
const FAILS = { Effect: ['die', 'fail', 'failCause', 'interrupt'] };
const COMPOSES_EFFECT = new Set(['andThen', 'as', 'asVoid', 'catch', 'catchCause', 'catchTag', 'ensuring', 'flatMap', 'map', 'mapBoth', 'mapError', 'onExit', 'provide', 'scoped', 'tap', 'tapError', 'withSpan']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const step = (node: ESTree.Node, subject: ESTree.Node): Step => (node.type === 'CallExpression' ? { node, callee: node.callee, subject, rest: node.arguments } : { node, callee: node, subject, rest: [] });

const curried = (node: ESTree.CallExpression): Step | undefined => {
    const {
        callee,
        arguments: [subject],
    } = node;
    return callee.type === 'CallExpression' && node.arguments.length === 1 && subject !== undefined && subject.type !== 'SpreadElement' ? { node, callee: callee.callee, subject, rest: callee.arguments } : undefined;
};

const native = (sourceCode: SourceCode, node: ESTree.Node | null | undefined): Step | undefined =>
    node?.type === 'CallExpression' && node.callee.type === 'MemberExpression' && Nodes.key(node.callee) !== 'pipe' && Members.of(sourceCode, node.callee) === undefined ? { node, callee: node.callee, subject: node.callee.object, rest: node.arguments } : undefined;

// --- [COMPOSITION] ---------------------------------------------------------------------

const Pipes = {
    steps: (sourceCode: SourceCode, node: ESTree.Node | null | undefined): readonly ESTree.Node[] => {
        const isCall = node?.type === 'CallExpression';
        const method = isCall && node.callee.type === 'MemberExpression' && Nodes.key(node.callee) === 'pipe' ? [node.callee.object, ...node.arguments] : [];
        return isCall && Members.is(sourceCode, node.callee, { Function: ['pipe'] }) ? node.arguments : method;
    },
    result: (sourceCode: SourceCode, node: ESTree.Node): ESTree.Node => (node.parent !== null && Pipes.steps(sourceCode, node.parent).at(-1) === node ? Pipes.result(sourceCode, node.parent) : node),
    calls: (sourceCode: SourceCode, selector: Selector): readonly ESTree.Node[] => Members.uses(sourceCode, selector).map((member) => Pipes.applied(sourceCode, member)?.node ?? member),
    applied: (sourceCode: SourceCode, callee: ESTree.Node): Step | undefined => {
        const node = Nodes.call(callee) ?? callee;
        const steps = Pipes.steps(sourceCode, node.parent);
        const subject = steps[steps.indexOf(node) - 1];
        const invocation = node.type === 'CallExpression' && node.arguments.length === 1 ? Nodes.call(node) : undefined;
        const direct = node.type === 'CallExpression' ? { node, callee, subject: node.arguments[0], rest: node.arguments.slice(1) } : undefined;
        return subject === undefined ? ((invocation === undefined ? undefined : curried(invocation)) ?? direct) : step(node, subject);
    },
    method: (sourceCode: SourceCode, node: ESTree.Node, names: ReadonlySet<string>): Step | undefined => {
        const called = native(sourceCode, node);
        return names.has(Nodes.key(called?.callee) ?? '') ? called : undefined;
    },
    next: (sourceCode: SourceCode, node: ESTree.Node): Step | undefined => {
        const { parent } = node;
        const isObject = parent?.type === 'MemberExpression' && parent.object === node;
        const steps = Pipes.steps(sourceCode, isObject ? parent.parent : parent);
        const position = steps.indexOf(node);
        const following = position === -1 ? undefined : steps[position + 1];
        const method = isObject ? native(sourceCode, Nodes.call(parent)) : undefined;
        const direct = parent?.type === 'CallExpression' && parent.arguments[0] === node ? (curried(parent) ?? { node: parent, callee: parent.callee, subject: node, rest: parent.arguments.slice(1) }) : method;
        const chained = position !== -1 && following === undefined && parent !== null ? Pipes.next(sourceCode, parent) : direct;
        return following === undefined ? chained : step(following, node);
    },
    runs: (sourceCode: SourceCode): readonly ESTree.Node[] =>
        Members.uses(sourceCode, RUNNERS)
            .flatMap((member) => {
                const uses = Scopes.uses(sourceCode, member);
                return Members.of(sourceCode, member)?.name.endsWith('With') === true ? uses.flatMap((use) => (Nodes.call(use) === undefined ? [] : Scopes.uses(sourceCode, use.parent ?? use))) : uses;
            })
            .filter((use) => Nodes.call(use) !== undefined || Pipes.steps(sourceCode, use.parent).indexOf(use) > 0),
    isIndefinite: (sourceCode: SourceCode, duration: ESTree.Node | null | undefined): boolean => {
        const value = Scopes.value(sourceCode, duration)?.value;
        return value === Infinity || value === 'Infinity' || Members.is(sourceCode, Scopes.origin(sourceCode, duration), { Duration: ['infinity'] });
    },
    canCancel: (sourceCode: SourceCode, node: ESTree.Node): boolean => {
        const result = Pipes.result(sourceCode, node);
        const { parent } = result;
        const reversed = parent?.type === 'CallExpression' && parent.arguments[1] === result && Members.is(sourceCode, Scopes.origin(sourceCode, parent.callee), RACES) ? { node: parent, callee: parent.callee, rest: parent.arguments.slice(0, 1) } : undefined;
        const next = Pipes.next(sourceCode, node) ?? reversed;
        const callee = Scopes.origin(sourceCode, next?.callee);
        const operation = Members.of(sourceCode, Nodes.head(callee));
        const name = operation?.module === 'Effect' ? operation.name : '';
        const option = callee?.type === 'CallExpression' ? callee.arguments[0] : next?.rest[0];
        const duration = name === 'timeoutOrElse' ? Scopes.property(sourceCode, option, 'duration') : option;
        const peer = Scopes.origin(sourceCode, option);
        const head = Nodes.head(peer);
        const staysOpen = Members.is(sourceCode, head, { Effect: ['never'] }) || (peer?.type === 'CallExpression' && Members.is(sourceCode, head, { Effect: ['sleep'] }) && Pipes.isIndefinite(sourceCode, peer.arguments[0]));
        const cannotWin = staysOpen || (name === 'race' && Members.is(sourceCode, head, FAILS));
        const races = Members.is(sourceCode, Nodes.head(callee), RACES);
        return (TIMEOUTS.has(name) && !Pipes.isIndefinite(sourceCode, duration)) || (races && peer !== undefined && !cannotWin) || (next !== undefined && (TIMEOUTS.has(name) || races || COMPOSES_EFFECT.has(name)) && Pipes.canCancel(sourceCode, next.node));
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pipes };
