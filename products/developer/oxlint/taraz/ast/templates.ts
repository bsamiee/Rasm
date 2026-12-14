import type { ESTree, SourceCode } from '@oxlint/plugins';
import { type Expression, parseExpressionAt } from 'acorn';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';

// --- [TYPES] ---------------------------------------------------------------------------

type Captures = Readonly<Record<string, ESTree.Node>>;
type Syntax = { readonly type: string; readonly start: number; readonly end: number };

// --- [CONSTANTS] -----------------------------------------------------------------------

const IGNORED = new Set(['end', 'raw', 'start', 'type']);
const parsed = new Map<string, Expression>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSyntax = (value: unknown): value is Syntax => typeof value === 'object' && value !== null && 'type' in value && typeof value.type === 'string';
const read = (node: Syntax, key: string): unknown => Reflect.get(node, key);

const every = <A>(items: readonly A[], held: Captures | undefined, step: (item: A, held: Captures) => Captures | undefined): Captures | undefined => items.reduce<Captures | undefined>((captures, item) => (captures === undefined ? undefined : step(item, captures)), held);

const matchValue = (sourceCode: SourceCode, pattern: unknown, value: unknown, held: Captures): Captures | undefined => {
    const list = Array.isArray(pattern) && Array.isArray(value) && pattern.length === value.length ? pattern.map((item: unknown, index): readonly [unknown, unknown] => [item, value[index]]) : undefined;
    const same = !Array.isArray(pattern) && Object.is(pattern ?? null, value ?? null) ? held : undefined;
    return isSyntax(pattern) ? Templates.match(sourceCode, pattern, Nodes.isNode(value) ? value : undefined, held) : list === undefined ? same : every(list, held, ([item, each], captures) => matchValue(sourceCode, item, each, captures));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Templates = {
    parse: (text: string): Expression => parsed.getOrInsertComputed(text, () => parseExpressionAt(text, 0, { ecmaVersion: 'latest', sourceType: 'module' })),
    children: (node: Syntax): readonly (readonly [key: string, child: Syntax])[] => Object.keys(node).flatMap((key) => [read(node, key)].flat().flatMap((child) => (isSyntax(child) ? [[key, child] as const] : []))),
    member: (node: Syntax): readonly [module: string, name: string] | undefined => {
        const pattern = node.type === 'CallExpression' ? read(node, 'callee') : node;
        const [object, property] = isSyntax(pattern) && pattern.type === 'MemberExpression' ? [read(pattern, 'object'), read(pattern, 'property')] : [];
        const [module, name] = [object, property].map((part) => (isSyntax(part) && part.type === 'Identifier' ? String(read(part, 'name')) : undefined));
        return module !== undefined && name !== undefined && /^[A-Z]/u.test(module) ? [module, name] : undefined;
    },
    match: (sourceCode: SourceCode, pattern: Syntax, node: ESTree.Node | null | undefined, held: Captures = {}): Captures | undefined => {
        const name = pattern.type === 'Identifier' ? String(read(pattern, 'name')) : undefined;
        const bound = name === undefined ? undefined : held[name];
        const member = Templates.member(pattern);
        const object = pattern.type === 'MemberExpression' ? read(pattern, 'object') : undefined;
        const global = isSyntax(object) && object.type === 'Identifier' && read(object, 'name') === 'globalThis' ? read(pattern, 'property') : undefined;
        const native = name === 'undefined' ? name : isSyntax(global) ? String(read(global, 'name')) : undefined;
        const stage = member === undefined || node === null || node === undefined ? undefined : (Pipes.steps(sourceCode, node).at(-1) ?? node);
        const callee = Nodes.head(stage);
        const selected = member !== undefined && Members.isCore(sourceCode, callee, { [member[0]]: [member[1]] });
        const step = selected && callee !== undefined && pattern.type === 'CallExpression' ? Pipes.applied(sourceCode, callee) : undefined;
        const isWhole = step?.node === stage && (step?.node.type !== 'CallExpression' || !step.node.optional);
        const fields = pattern.type === 'ObjectExpression' ? Templates.children(pattern).map(([, field]) => field) : undefined;
        return node === null || node === undefined || node.type === 'SpreadElement'
            ? undefined
            : name?.startsWith('$') === true
              ? bound === undefined
                  ? { ...held, [name]: node }
                  : Scopes.same(sourceCode, bound, node)
                    ? held
                    : undefined
              : native !== undefined
                ? Scopes.isGlobal(sourceCode, node, native)
                    ? held
                    : undefined
                : member !== undefined && pattern.type === 'CallExpression'
                  ? isWhole && step !== undefined
                      ? matchValue(sourceCode, read(pattern, 'arguments'), step.subject === undefined ? [] : [step.subject, ...step.rest], held)
                      : undefined
                  : member !== undefined
                    ? selected
                        ? held
                        : undefined
                    : fields !== undefined
                      ? node.type === 'ObjectExpression' && node.properties.length === fields.length
                          ? every(fields, held, (field, captures) => {
                                const key = read(field, 'key');
                                return matchValue(sourceCode, read(field, 'value'), Nodes.property(node, isSyntax(key) ? String(read(key, 'name')) : ''), captures);
                            })
                          : undefined
                      : node.type === pattern.type
                        ? every(
                              Object.keys(pattern).filter((key) => !IGNORED.has(key)),
                              held,
                              (key, captures) => matchValue(sourceCode, read(pattern, key), Reflect.get(node, key), captures),
                          )
                        : undefined;
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Captures, type Syntax, Templates };
