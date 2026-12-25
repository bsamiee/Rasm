import type { ESTree, Fix, Ranged } from '@oxlint/plugins';
import { type Expression, parseExpressionAt } from 'acorn';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';

// --- [VALUES] --------------------------------------------------------------------------

const DERIVED = new Set(['end', 'raw', 'start', 'type']);
const RANKS = new Map([
    ['SequenceExpression', 0],
    ['ArrowFunctionExpression', 1],
    ['AssignmentExpression', 1],
    ['YieldExpression', 1],
    ['ConditionalExpression', 2],
    ['LogicalExpression', 3],
    ['BinaryExpression', 5],
    ['TSAsExpression', 5],
    ['TSSatisfiesExpression', 5],
    ['AwaitExpression', 6],
    ['TSTypeAssertion', 6],
    ['UnaryExpression', 6],
    ['UpdateExpression', 7],
]);
const SLOTS = new Map<string, Readonly<Record<string, number>>>([
    ['AwaitExpression', { argument: 6 }],
    ['BinaryExpression', { left: 6, right: 6 }],
    ['CallExpression', { callee: 8 }],
    ['ClassDeclaration', { superClass: 8 }],
    ['ClassExpression', { superClass: 8 }],
    ['ConditionalExpression', { test: 3 }],
    ['LogicalExpression', { left: 4, right: 4 }],
    ['MemberExpression', { object: 8 }],
    ['NewExpression', { callee: 8 }],
    ['TSAsExpression', { expression: 6 }],
    ['TSNonNullExpression', { expression: 8 }],
    ['TSSatisfiesExpression', { expression: 6 }],
    ['TaggedTemplateExpression', { tag: 8 }],
    ['UnaryExpression', { argument: 6 }],
]);
const CONTINUATIONS = /^[\(+\-\/<\[`]/v;
const BLOCK_STARTS = /^(?:\{|(?:async )?function|class|let ?\[)/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Captures = Readonly<Record<string, ESTree.Node>>;
type Matcher = (program: Program, value: unknown, found: Captures) => Captures | undefined;
type Syntax = { readonly type: string; readonly start: number; readonly end: number; readonly operator?: string };
type Fragment = { readonly type: ESTree.Node['type']; readonly range: Fix['range']; readonly text: string };

class Template {
    static readonly #templates = new Map<string, Template>();
    static readonly of = (text: string): Template => Template.#templates.getOrInsertComputed(text, () => new Template(text));

    readonly #text: string;
    readonly #syntax: Expression;
    #matcher?: Matcher;

    constructor(text: string) {
        this.#text = text;
        this.#syntax = parseExpressionAt(text, 0, { ecmaVersion: 'latest', sourceType: 'module' });
    }

    get root(): string {
        const owner = read(read(this.#syntax, 'callee'), 'object');
        return memberOf(this.#syntax)?.join('.') ?? `globalThis.${isSyntax(owner) ? globalOf(owner) : ''}`;
    }

    match(program: Program, node: ESTree.Node): Captures | undefined {
        this.#matcher ??= compile(this.#syntax);
        return this.#matcher(program, node, {});
    }

    write(program: Program, node: ESTree.Node, captures: Readonly<Record<string, ESTree.Node | Fragment>>, wrap = (text: string): string => text): readonly Fix[] | undefined {
        const { steps, position, pipe: chain } = stages(program, node);
        const given = this.#text;
        const call = this.#syntax.type === 'CallExpression' ? this.#syntax : undefined;
        const [subject, input] = call?.arguments ?? [];
        const value = subject === undefined ? undefined : captures[given.slice(subject.start, subject.end)];
        const start = value === undefined || 'text' in value ? 0 : steps.indexOf(value) + 1;
        const step = start > 0 && start <= position && steps.length - (position - start) > 2 ? steps[start] : undefined;
        const template = call === undefined || step === undefined ? given : `${given.slice(0, call.callee.end)}${input === undefined ? '' : `(${given.slice(input.start)}`}`;
        const syntax = step === undefined ? this.#syntax : Template.of(template).#syntax;
        const pipe = step === undefined ? chain : null;
        const first = pipe === null ? undefined : steps[0];
        const next = pipe === null ? undefined : steps[position + 1];
        const isMethod = pipe?.type === 'CallExpression' && !pipe.arguments.some((argument) => argument === first);
        const site = pipe !== null && (next === undefined || isMethod) ? pipe : node;
        const range: [number, number] = next === undefined || first === undefined ? [(step ?? site).range[0], site.range[1]] : [first.range[0], isMethod ? next.range[0] : node.range[1]];
        const kept = Object.entries(captures).flatMap(([label, piece]) => (template.includes(label) ? [fragment(program, piece)] : []));
        const plan = importing(program, node, { replaced: { range }, kept, modules: new Set(modulesOf(syntax)) });
        const captured = captures[template];
        const root = captured === undefined ? syntax : { ...captured, type: fragment(program, captured).type, start: 0, end: 0 };
        const text = render(template, syntax, (part, owner, slot) => {
            const capture = captures[template.slice(part.start, part.end)];
            const piece = capture && fragment(program, capture);
            const global = part.type === 'MemberExpression' ? globalOf(part) : undefined;
            const [module] = part.type === 'MemberExpression' ? (memberOf(part) ?? []) : [];
            const own = piece === undefined ? undefined : { start: part.start, end: part.end, text: enclose(piece.text, { ...capture, type: piece.type, start: 0, end: 0 }, owner, slot) };
            const native = global === undefined || program.binds(node, global) ? undefined : { start: part.start, end: part.end, text: global };
            return own ?? native ?? (module === undefined ? undefined : { start: part.start, end: part.start + module.length, text: plan?.names.get(module) ?? module });
        });
        const placed = next === undefined ? place(text, root, site) : text;
        const continued = next !== undefined && isMethod ? `${enclose(text, root, { type: 'MemberExpression', start: 0, end: 0 }, 'object')}.pipe(` : placed;
        const opened = Node.closest(site, Node.is('ExpressionStatement'))?.range[0];
        const continues = opened === site.range[0] && ![undefined, ';', '{', '}'].includes(program.source.getTokenBefore(site)?.value) && CONTINUATIONS.test(continued);
        const isAmbiguous = continues || (opened === range[0] && BLOCK_STARTS.test(continued));
        const written: readonly string[] = template.match(/\$\w+/gv) ?? [];
        const repeats = Object.entries(captures).some(([label, { type }]) => written.indexOf(label) !== written.lastIndexOf(label) && !['Identifier', 'Literal'].includes(type));
        const losesType = program.all(site, isTyped, (child) => !kept.some((piece) => Node.contains(piece, child))).some((type) => Node.contains({ range }, type));
        return plan === undefined || isAmbiguous || losesType || repeats ? undefined : [...plan.edits, { range, text: wrap(continued) }];
    }

    static rewrite(program: Program, node: ESTree.Node | undefined, rows: Readonly<Record<string, string>>): readonly Fix[] | undefined {
        return node === undefined
            ? undefined
            : Object.entries(rows)
                  .values()
                  .flatMap(([from, to]) => {
                      const captures = Template.of(from).match(program, node);
                      return captures === undefined ? [] : [Template.of(to).write(program, node, captures)];
                  })
                  .take(1)
                  .toArray()[0];
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SYNTAX]

const isSyntax = (value: unknown): value is Syntax => typeof value === 'object' && value !== null && 'type' in value && typeof value.type === 'string';
const read = (node: unknown, key: string): unknown => (isSyntax(node) ? Reflect.get(node, key) : undefined);
const nameOf = (node: unknown): string | undefined => {
    const text = isSyntax(node) && node.type === 'Identifier' ? read(node, 'name') : undefined;
    return typeof text === 'string' ? text : undefined;
};
const childrenOf = (node: Syntax): readonly (readonly [key: string, child: Syntax])[] =>
    Object.keys(node).flatMap((key) =>
        [read(node, key)]
            .flat()
            .filter(isSyntax)
            .map((child) => [key, child] as const),
    );
const memberOf = (pattern: Syntax): readonly [module: string, operation: string] | undefined => {
    const path = pattern.type === 'CallExpression' ? read(pattern, 'callee') : pattern;
    const module = nameOf(read(path, 'object'));
    const operation = nameOf(read(path, 'property'));
    return module !== undefined && operation !== undefined && /^[A-Z]/v.test(module) ? [module, operation] : undefined;
};
const globalOf = (pattern: Syntax): string | undefined => nameOf(pattern) ?? (nameOf(read(pattern, 'object')) === 'globalThis' ? nameOf(read(pattern, 'property')) : undefined);

// --- [MATCHING]

const refine =
    (holds: (program: Program, node: ESTree.Node) => boolean): Matcher =>
    (program, value, found) =>
        Node.isNode(value) && holds(program, value) ? found : undefined;
const sequence =
    (matches: readonly Matcher[]): Matcher =>
    (program, values, found) =>
        Array.isArray(values) && values.length === matches.length ? matches.reduce<Captures | undefined>((captures, match, index) => (captures === undefined ? undefined : match(program, values[index], captures)), found) : undefined;

const FORMS: readonly ((pattern: Syntax) => Matcher | undefined)[] = [
    (pattern) => {
        const label = nameOf(pattern);
        return label?.startsWith('$') === true
            ? (program, value, found) => {
                  const node = Node.isNode(value) && value.type !== 'SpreadElement' ? value : undefined;
                  const bound = found[label];
                  const repeated = node !== undefined && bound !== undefined && program.same(bound, node) ? found : undefined;
                  return node === undefined || bound !== undefined ? repeated : { ...found, [label]: node };
              }
            : undefined;
    },
    (pattern) => {
        const label = globalOf(pattern);
        return label === undefined ? undefined : refine((program, node) => program.isGlobal(node, label));
    },
    (pattern) => {
        const [module, operation] = memberOf(pattern) ?? [];
        const inputs = pattern.type === 'CallExpression' ? compile(read(pattern, 'arguments')) : undefined;
        const isNamed = (program: Program, node: Node) => program.member(node)?.module === module && program.member(node)?.name === operation;
        const called: Matcher = (program, value, found) => {
            const stage = Node.isNode(value) ? (program.steps(value).at(-1) ?? value) : undefined;
            const callee = Node.head(stage);
            const step = callee !== undefined && isNamed(program, callee) ? program.applied(callee) : undefined;
            const isWhole = step?.node === stage && (stage?.type !== 'CallExpression' || !stage.optional);
            return step !== undefined && isWhole ? inputs?.(program, step.subject === undefined ? [] : [step.subject, ...step.rest], found) : undefined;
        };
        const named = inputs === undefined ? refine(isNamed) : called;
        return module === undefined || operation === undefined ? undefined : named;
    },
    (pattern) => {
        const params = pattern.type === 'ArrowFunctionExpression' ? read(pattern, 'params') : undefined;
        const body = compile(read(pattern, 'body'));
        return Array.isArray(params) && params.length === 0
            ? (program, value, found) => {
                  const callable = Node.isNode(value) && Node.isCallable(value) && !value.async && !value.generator && value.params.every(({ type }) => type === 'Identifier') && program.isUnread(value) ? value : undefined;
                  return callable === undefined ? undefined : body(program, Node.returned(callable), found);
              }
            : undefined;
    },
    (pattern) => {
        const fields = pattern.type === 'ObjectExpression' ? childrenOf(pattern).map(([, field]) => ({ key: nameOf(read(field, 'key')) ?? '', match: compile(read(field, 'value')) })) : undefined;
        const values = sequence((fields ?? []).map(({ match }) => match));
        return fields === undefined
            ? undefined
            : (program, value, found) => {
                  const given = Node.isNode(value) && value.type === 'ObjectExpression' && value.properties.length === fields.length ? fields.map(({ key }) => Node.property(value, key)) : undefined;
                  return values(program, given, found);
              };
    },
    (pattern) => {
        const keys = Object.keys(pattern).filter((key) => !DERIVED.has(key));
        const label = read(pattern, 'computed') === false ? nameOf(read(pattern, 'property')) : undefined;
        const fields = sequence(keys.map((key) => (key === 'property' && label !== undefined ? (_, value, found) => (nameOf(value) === label ? found : undefined) : compile(read(pattern, key)))));
        return (program, value, found) => {
            const node = Node.isNode(value) && value.type === 'TSAsExpression' && Node.isConst(value.typeAnnotation) ? value.expression : value;
            const isShaped = Node.isNode(node) && node.type === pattern.type && (program.source.visitorKeys[node.type] ?? []).every((key) => key in pattern || [read(node, key) ?? []].flat().length === 0);
            return isShaped
                ? fields(
                      program,
                      keys.map((key) => read(node, key)),
                      found,
                  )
                : undefined;
        };
    },
];

const compile = (pattern: unknown): Matcher => {
    const list = Array.isArray(pattern) ? sequence(pattern.map(compile)) : undefined;
    const node = isSyntax(pattern)
        ? FORMS.values()
              .map((form) => form(pattern))
              .find((matcher) => matcher !== undefined)
        : undefined;
    return list ?? node ?? ((_, value, found) => (Object.is(pattern ?? null, value ?? null) ? found : undefined));
};

// --- [WRITING]

const modulesOf = (syntax: Syntax): readonly string[] => [...(memberOf(syntax)?.slice(0, 1) ?? []), ...childrenOf(syntax).flatMap(([, child]) => modulesOf(child))];

const render = (text: string, syntax: Syntax, replace: (node: Syntax, parent: Syntax | null, slot: string | undefined) => { readonly start: number; readonly end: number; readonly text: string } | undefined): string => {
    const pieces = (node: Syntax, parent: Syntax | null, slot?: string): readonly NonNullable<ReturnType<typeof replace>>[] => {
        const piece = replace(node, parent, slot);
        return piece === undefined ? childrenOf(node).flatMap(([key, child]) => pieces(child, node, key)) : [piece];
    };
    return pieces(syntax, null).reduceRight((rendered, { start, end, text: written }) => rendered.slice(0, start) + written + rendered.slice(end), text);
};

const isTyped = Node.is('TSTypeAnnotation', 'TSTypeParameterInstantiation');

const enclose = (text: string, child: Syntax, parent: Syntax | null, slot: string | undefined): string => {
    const isChained = parent?.type === 'LogicalExpression' && child.operator === parent.operator;
    const needed = parent === null ? 0 : (SLOTS.get(parent.type)?.[slot ?? ''] ?? 1);
    const opens = text.startsWith('{') && parent?.type === 'ArrowFunctionExpression' && slot === 'body';
    return (!isChained && (RANKS.get(child.type) ?? 8) < needed) || opens ? `(${text})` : text;
};

const place = (text: string, syntax: Syntax, site: ESTree.Node): string => {
    const { parent } = site;
    return enclose(text, syntax, parent, parent === null ? undefined : childrenOf(parent).find(([, child]) => child === site)?.[0]);
};

const stages = (program: Program, node: ESTree.Node) => {
    const steps = node.parent === null ? [] : program.steps(node.parent);
    const position = steps.indexOf(node);
    return { steps, position, pipe: position > 0 ? node.parent : null };
};

const fragment = (program: Program, piece: ESTree.Node | Fragment): Fragment => {
    const { pipe } = 'text' in piece ? { pipe: null } : stages(program, piece);
    const whole = 'text' in piece ? piece : { type: piece.type, range: piece.range, text: program.text(piece) };
    return pipe === null ? whole : { type: pipe.type, range: [pipe.range[0], piece.range[1]], text: `${program.source.text.slice(pipe.range[0], piece.range[1])})` };
};

const importing = (program: Program, site: ESTree.Node, { replaced, kept, modules }: { readonly replaced: Ranged; readonly kept: readonly Ranged[]; readonly modules: ReadonlySet<string> }) => {
    const rows = program.imports.filter(({ typeOnly }) => !typeOnly);
    const seen = rows.filter(({ variable }) => program.lookup(site, variable.name) === variable);
    const bound = new Map(seen.flatMap(({ module, name, variable }) => (module === '' || name === undefined ? [[name ?? module, variable.name] as const] : [])));
    const root = bound.get('');
    const names = new Map([...modules].map((module) => [module, bound.get(module) ?? (root === undefined ? module : `${root}.${module}`)] as const));
    const missing = root === undefined ? [...modules].filter((module) => !bound.has(module)) : [];
    const isFree = missing.every((module) => !program.binds(site, module) && program.globals(new Set([module])).every(({ node }) => node.type !== 'Identifier'));
    const unused = new Set(rows.filter(({ variable: { name, references } }) => references.length > 0 && !names.values().toArray().includes(name) && references.every(({ identifier }) => Node.contains(replaced, identifier) && !kept.some((piece) => Node.contains(piece, identifier)))).map(({ specifier }) => specifier));
    const listed = (declaration: ESTree.ImportDeclaration) => declaration.specifiers.filter((specifier) => specifier.type === 'ImportSpecifier');
    const declarations = [...new Set(rows.map(({ declaration }) => declaration))];
    const roots = declarations.filter((declaration) => declaration.source.value === 'effect' && listed(declaration).length > 0);
    const target = missing.length === 0 ? undefined : (roots[0] ?? declarations[0]);
    const edits = declarations.flatMap((declaration): readonly Fix[] => {
        const specifiers = listed(declaration);
        const [first] = specifiers;
        const last = specifiers.at(-1);
        const [start, end] = declaration.range;
        const isList = target === declaration && roots.includes(declaration);
        const texts = [...specifiers.filter((specifier) => !unused.has(specifier)).map((specifier) => program.text(specifier)), ...(isList ? missing : [])];
        const separate = target === declaration && !isList ? missing.map((module) => `import * as ${module} from 'effect/${module}';\n`).join('') : '';
        const isEmpty = texts.length === 0 && declaration.specifiers.every((specifier) => unused.has(specifier));
        const isListed = !isEmpty && first !== undefined && last !== undefined && (isList || texts.length < specifiers.length);
        return [
            ...(isListed ? [{ range: [first.range[0], last.range[1]], text: texts.toSorted((left, right) => Number(left > right) - Number(left < right)).join(', ') } satisfies Fix] : []),
            ...(isEmpty || separate !== '' ? [{ range: [start, isEmpty ? end + Number(program.source.text[end] === '\n') : start], text: separate } satisfies Fix] : []),
        ];
    });
    return isFree && (missing.length === 0 || target !== undefined) ? { edits, names } : undefined;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Template };
