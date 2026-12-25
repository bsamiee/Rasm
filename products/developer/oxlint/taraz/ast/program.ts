import { isBuiltin } from 'node:module';
import type { Definition, ESTree, Reference, Scope, SourceCode, Variable } from '@oxlint/plugins';
import { Node } from '#/ast/node';
import type { Selector } from '#/ast/selector';

// --- [VALUES] --------------------------------------------------------------------------

const FAMILY = /^(?:effect|@effect\/[^\/]+)(?:\/|$)/v;
const MODULE = /^[A-Z]/v;
const HOSTS = new Set(['globalThis', 'self', 'window']);
const ARRAY_COPIES = new Set(['concat', 'filter', 'flat', 'flatMap', 'map', 'slice', 'toReversed', 'toSorted', 'toSpliced', 'with']);
const ARRAY_BUILDERS = [['empty', 'make'], ['copy', 'getSomes', 'reverse'], ['filter', 'filterMap', 'flatMap', 'makeBy', 'map', 'range', 'sort'], ['sortWith']];
const TIMEOUTS = new Set(['timeout', 'timeoutOption', 'timeoutOrElse']);
const RUNNERS = { Effect: /^run(?:Callback|Fork|(?:Promise|Sync)(?:Exit)?)(?:With)?$/v } satisfies Selector;
const RACES = { Effect: ['race', 'raceFirst'] } satisfies Selector;
const FAILS = { Effect: ['die', 'fail', 'failCause', 'interrupt'] } satisfies Selector;
const COMPOSES_EFFECT = new Set(['andThen', 'as', 'asVoid', 'catch', 'catchCause', 'catchTag', 'ensuring', 'flatMap', 'map', 'mapBoth', 'mapError', 'onExit', 'provide', 'scoped', 'tap', 'tapError', 'withSpan']);

// --- [TYPES] ---------------------------------------------------------------------------

type Member = { readonly module: string; readonly name: string; readonly source: string };
type Callable = ESTree.Function | ESTree.ArrowFunctionExpression;
type Import = { readonly declaration: ESTree.ImportDeclaration; readonly module: string; readonly name: string | undefined; readonly source: string; readonly specifier: ESTree.Node; readonly typeOnly: boolean; readonly variable: Variable };
type Named = { readonly node: ESTree.Node; readonly name: string };
type Method = ESTree.CallExpression & { readonly callee: ESTree.MemberExpression };
type Field = { readonly key?: string | undefined; readonly node: ESTree.Node; readonly value?: ESTree.Node; readonly isAccessor: boolean };
type Static = { readonly value: string | number | bigint | boolean | null | undefined };
type Step = { readonly node: ESTree.Node; readonly callee: ESTree.Node; readonly subject?: ESTree.Node | undefined; readonly rest: readonly ESTree.Node[] };

class Program {
    static readonly #programs = new WeakMap<SourceCode['ast'], Program>();
    static readonly of = (source: SourceCode): Program => Program.#programs.getOrInsertComputed(source.ast, () => new Program(source));

    readonly source: SourceCode;
    #references?: ReadonlyMap<ESTree.Node, Reference>;
    #variables?: ReadonlyMap<ESTree.Node, Variable>;
    #imports?: readonly Import[];
    #members?: { readonly nodes: ReadonlyMap<ESTree.Node, Member>; readonly modules: ReadonlyMap<string, readonly (readonly [ESTree.Node, Member])[]> };

    constructor(source: SourceCode) {
        this.source = source;
    }

    text(node: ESTree.Node): string {
        return this.source.getText(node);
    }

    // --- [NAMES]

    get #referenced(): ReadonlyMap<ESTree.Node, Reference> {
        this.#references ??= new Map(this.source.scopeManager.scopes.flatMap(({ references }) => references.map((reference) => [reference.identifier, reference])));
        return this.#references;
    }

    get #named(): ReadonlyMap<ESTree.Node, Variable> {
        this.#variables ??= new Map([
            ...this.source.scopeManager.scopes.flatMap(({ variables }) => variables.flatMap((variable) => variable.identifiers.map((identifier) => [identifier, variable] as const))),
            ...this.#referenced.values().flatMap(({ identifier, resolved }) => (resolved === null ? [] : [[identifier, resolved] as const])),
        ]);
        return this.#variables;
    }

    variable(name: Node | Variable): Variable | undefined {
        return name === null || name === undefined || 'defs' in name ? (name ?? undefined) : this.#named.get(name);
    }

    definition(name: Node | Variable): Definition | undefined {
        const defs = this.variable(name)?.defs;
        return defs?.find(({ node }) => node.type !== 'TSTypeAliasDeclaration' && node.type !== 'TSInterfaceDeclaration') ?? defs?.[0];
    }

    parameter(node: Node | Variable): { readonly callable: Callable; readonly position: number } | undefined {
        const definition = this.definition(node);
        return definition?.type === 'Parameter' && Node.isCallable(definition.node) ? { callable: definition.node, position: definition.node.params.indexOf(definition.name) } : undefined;
    }

    callable(node: Node): Callable | undefined {
        const origin = this.origin(node);
        const { type, node: declared } = this.definition(origin) ?? {};
        const value = type === 'FunctionName' && this.isFixed(origin) ? declared : origin;
        return Node.isCallable(value) ? value : undefined;
    }

    lookup(from: ESTree.Node | Scope | null, name: string): Variable | undefined {
        const scope = from === null || 'through' in from ? from : this.source.getScope(from);
        return scope === null ? undefined : (scope.set.get(name) ?? this.lookup(scope.upper, name));
    }

    binds(from: ESTree.Node | Scope, name: string): boolean {
        return (this.lookup(from, name)?.defs.length ?? 0) > 0;
    }

    reads(name: Node | Variable): readonly ESTree.Node[] {
        return (this.variable(name)?.references ?? []).filter(({ init }) => !init).map(({ identifier }) => identifier);
    }

    isFixed(name: Node | Variable): boolean {
        return this.variable(name)?.references.every((reference) => reference.init || !reference.isWrite()) === true;
    }

    isGlobal(node: Node, ...names: readonly string[]): boolean {
        const isNamed = (identifier: Node, globals: readonly string[]): boolean => identifier?.type === 'Identifier' && globals.includes(identifier.name) && (this.variable(identifier)?.defs.length ?? 0) === 0;
        return isNamed(node, names) || (node?.type === 'MemberExpression' && names.includes(Node.key(node) ?? '') && isNamed(node.object, [...HOSTS]));
    }

    globals(names: ReadonlySet<string>): readonly Named[] {
        const reached = (host: ESTree.Node): readonly Named[] =>
            this.uses(host)
                .map((use) => Node.access(use))
                .flatMap(({ member, name }) => (member === undefined ? [] : named(member, name)));
        const named = (node: ESTree.Node, name: string): readonly Named[] => (names.has(name) || !HOSTS.has(name) ? [{ node, name }].filter(() => names.has(name)) : reached(node));
        return this.#referenced
            .values()
            .filter(({ resolved }) => (resolved?.defs.length ?? 0) === 0)
            .flatMap(({ identifier }) => named(identifier, identifier.name))
            .toArray();
    }

    methods(...names: readonly string[]): readonly Method[] {
        const isMethod = (call: ESTree.CallExpression | undefined): call is Method => call?.callee.type === 'MemberExpression' && names.includes(this.key(call.callee) ?? '');
        return this.source.text
            .matchAll(new RegExp(String.raw`\b(?:${names.join('|')})\b|\](?=\s*\()`, 'gv'))
            .map(({ index }) => this.source.getNodeByRangeIndex(index))
            .flatMap((node) => [Node.call(Node.as(node, 'MemberExpression') ?? Node.owner(node, 'MemberExpression', 'property'))].filter(isMethod))
            .toArray();
    }

    references(within: ESTree.Node): readonly Reference[] {
        return this.#referenced
            .values()
            .filter(({ identifier }) => Node.contains(within, identifier))
            .toArray();
    }

    fits(node: ESTree.Node, site: ESTree.Node): boolean {
        return this.references(node).every(({ identifier, resolved }) => {
            const seen = this.lookup(site, identifier.name);
            return seen === (resolved ?? undefined) || (seen?.defs.length ?? 0) + (resolved?.defs.length ?? 0) === 0 || resolved?.identifiers.some((declared) => Node.contains(node, declared)) === true;
        });
    }

    isClosed(node: ESTree.Node): boolean {
        return !this.isSuspended(node) && this.references(node).every(({ resolved }) => resolved === null || Program.isModuleLevel(resolved) || resolved.identifiers.every((identifier) => Node.contains(node, identifier)));
    }

    isUnread(callable: Callable): boolean {
        return this.source
            .getDeclaredVariables(callable)
            .filter(({ defs }) => defs.some(({ type }) => type === 'Parameter'))
            .every(({ references }) => references.every((reference) => !reference.isRead()));
    }

    static isModuleLevel({ scope }: Variable): boolean {
        return scope.type === 'module' || scope.type === 'global';
    }

    // --- [VALUES]

    initializer(node: ESTree.Node): ESTree.Node | undefined {
        const declarator = Node.constant(this.definition(node)?.node);
        return declarator?.id.type === 'Identifier' ? (declarator.init ?? undefined) : undefined;
    }

    bound(init: Node): Variable | undefined {
        const declarator = Node.owner(init, 'VariableDeclarator', 'init');
        return Node.constant(declarator)?.id.type === 'Identifier' ? this.variable(declarator?.id) : undefined;
    }

    origin(node: Node, mode: 'value' | 'unescaped' = 'value'): ESTree.Node | undefined {
        return Node.acyclic<ESTree.Node | undefined>(undefined, (given, again) => {
            const value = Node.unwrap(given);
            const initializer = mode === 'unescaped' && this.reads(value).some((read) => read !== value) ? undefined : this.initializer(value);
            return initializer === undefined ? value : again(initializer);
        })(node);
    }

    literal<const T extends 'ArrayExpression' | 'ObjectExpression'>(node: Node, type: T): (ESTree.Node & { readonly type: T }) | undefined {
        return Node.as(this.origin(node, 'unescaped'), type);
    }

    uses(node: ESTree.Node): readonly ESTree.Node[] {
        const wrapper = Node.as(node.parent, 'TSAsExpression', 'TSSatisfiesExpression', 'TSNonNullExpression', 'TSInstantiationExpression');
        const declarator = Node.owner(node, 'VariableDeclarator', 'init');
        const isAlias = declarator?.id.type === 'Identifier' && declarator.parent.type === 'VariableDeclaration' && (declarator.parent.kind === 'const' || declarator.parent.kind === 'let');
        const variable = isAlias ? this.variable(declarator.id) : Node.as(node, 'FunctionDeclaration')?.id;
        return [node, ...(wrapper?.expression === node ? this.uses(wrapper) : []), ...(this.isFixed(variable) ? this.reads(variable).flatMap((read) => this.uses(read)) : [])];
    }

    value(node: Node): Static | undefined {
        return Node.acyclic<Static | undefined>(undefined, (given, again) => {
            const expression = Node.unwrap(given);
            const known = Node.match<Static | undefined>(expression, {
                Literal: (literal) => ('regex' in literal ? undefined : { value: literal.value }),
                TemplateLiteral: ({ expressions, quasis: [only] }) => (expressions.length === 0 && typeof only?.value.cooked === 'string' ? { value: only.value.cooked } : undefined),
                UnaryExpression: ({ operator, argument }) => UNARY[operator]?.(again(argument)),
                Identifier: (name) => again(this.initializer(name)),
            });
            const isInfinite = this.isGlobal(expression, 'Infinity') || (Node.key(expression) === 'POSITIVE_INFINITY' && expression.type === 'MemberExpression' && this.isGlobal(expression.object, 'Number'));
            const constant = isInfinite ? { value: Infinity } : undefined;
            return known ?? (this.isGlobal(expression, 'undefined') ? { value: undefined } : constant);
        })(node);
    }

    key(node: ESTree.Node): string | undefined {
        const keyed = Node.as(node, 'MemberExpression', 'MethodDefinition', 'Property', 'PropertyDefinition');
        const value = keyed?.computed === true ? this.value(keyed.type === 'MemberExpression' ? keyed.property : keyed.key) : undefined;
        return Node.key(node) ?? (value === undefined ? undefined : String(value.value));
    }

    same(left: ESTree.Node, right: ESTree.Node): boolean {
        const value = this.value(left);
        const other = value === undefined ? undefined : this.value(right);
        return this.equal(left, right) || (value !== undefined && other !== undefined && Object.is(value.value, other.value));
    }

    fields(input: Node): readonly (Field | undefined)[] {
        return Node.acyclic<readonly (Field | undefined)[]>([undefined], (given, again) => {
            const node = this.origin(given, 'unescaped');
            const call = Node.as(node, 'CallExpression');
            const callee = Node.as(call?.callee, 'MemberExpression');
            const method = call?.optional === false && callee?.optional === false && this.isGlobal(callee.object, 'Object') ? Node.key(callee) : undefined;
            const [first, ...rest] = call?.arguments ?? [];
            const copied = (source: Node) => again(source).map((field) => field && { ...field, isAccessor: false });
            const read = Node.match<readonly (Field | undefined)[]>(node, {
                ObjectExpression: ({ properties }) =>
                    properties.flatMap((property) => {
                        const key = this.key(property);
                        const getter = property.type === 'Property' && property.kind === 'get' ? Node.returned(property.value) : undefined;
                        const value = property.type === 'Property' && property.kind === 'init' ? property.value : getter;
                        const named = { key, node: property, ...(value !== undefined && { value }), isAccessor: getter !== undefined };
                        const own = Node.isPrototype(property) ? { node: property, isAccessor: false } : named;
                        return property.type === 'SpreadElement' ? copied(property.argument) : [key === undefined ? undefined : own];
                    }),
                Identifier: () => (this.definition(node)?.node.type === 'ImportNamespaceSpecifier' ? [undefined, { node: given, value: given, isAccessor: false }] : [undefined]),
            });
            const target = this.origin(first, 'unescaped');
            const isPlain = Node.isCallable(target) || Node.as(target, 'ObjectExpression')?.properties.every((property) => property.type === 'Property' && property.kind === 'init' && ![undefined, '__proto__'].includes(this.key(property))) === true;
            const pairs = method === 'fromEntries' && rest.length === 0 ? Node.as(target, 'ArrayExpression')?.elements : undefined;
            const listed = pairs?.map((entry) => {
                const pair = this.literal(entry, 'ArrayExpression');
                const [key, value, ...others] = pair?.elements ?? [];
                const known = this.value(key);
                return pair === undefined || known === undefined || value === null || value === undefined || value.type === 'SpreadElement' || others.length > 0 ? undefined : { key: String(known.value), node: pair, value, isAccessor: false };
            });
            const joined = method === 'assign' && isPlain ? [first, ...rest].flatMap(copied) : undefined;
            return read ?? joined ?? listed ?? (method === 'freeze' && rest.length === 0 ? again(first) : [undefined]);
        })(input);
    }

    property(node: Node, name: string): ESTree.Node | null | undefined {
        const fields = this.fields(node);
        const at = fields.findLastIndex((field) => field?.key === undefined || field.key === name);
        const value = fields[at]?.key === name && !fields[at].isAccessor ? fields[at].value : undefined;
        return at === -1 || node === null || node === undefined || this.value(node) !== undefined ? null : value;
    }

    option(node: Node, name: string): Static | undefined {
        const property = this.property(node, name);
        return property === null ? { value: undefined } : this.value(property);
    }

    isOption(node: Node, name: string, values: readonly Static['value'][]): boolean {
        const known = this.option(node, name);
        return known !== undefined && values.includes(known.value);
    }

    annotation(node: Node): ESTree.TSType | undefined {
        return Node.annotation(this.definition(node)?.name);
    }

    isArray(node: ESTree.Node, mode: 'array' | 'fresh' = 'array'): boolean {
        const subject = Node.unwrap(node);
        const origin = this.origin(subject);
        const initial = origin === subject || (origin !== undefined && origin.range[1] <= subject.range[0]) ? origin : undefined;
        const awaited = Node.as(initial, 'AwaitExpression');
        const value = awaited === undefined ? initial : Node.unwrap(awaited.argument);
        const construction = Node.as(value, 'CallExpression', 'NewExpression');
        const callee = construction?.callee;
        const method = Node.key(callee) ?? '';
        const member = this.member(callee);
        const input = construction?.arguments[0];
        const arity = member?.module === 'Array' && construction?.type === 'CallExpression' ? construction.arguments.length : -1;
        const built = ARRAY_BUILDERS.findIndex((names) => names.includes(member?.name ?? ''));
        const isOwned = input?.type === 'NewExpression' && this.isGlobal(input.callee, 'Set', 'Map');
        const receiver = Node.as(callee, 'MemberExpression')?.object;
        const isBuilt =
            value?.type === 'ArrayExpression' ||
            this.isGlobal(callee, 'Array') ||
            (this.isGlobal(receiver, 'Array') && (method === 'from' || method === 'of')) ||
            (receiver !== undefined && ARRAY_COPIES.has(method) && this.isArray(receiver)) ||
            (built !== -1 && arity >= built) ||
            (member?.name === 'fromIterable' && arity === 1 && (mode === 'array' || isOwned || (input !== undefined && this.isArray(input, 'fresh'))));
        return (awaited === undefined ? isBuilt : this.isGlobal(receiver, 'Array') && method === 'fromAsync') || (mode === 'array' && this.isArrayType(this.annotation(subject)));
    }

    isArrayType(annotation: ESTree.TSType | null | undefined): boolean {
        const type = Node.mutable(annotation);
        const name = Node.as(Node.typeName(type), 'Identifier');
        return type?.type === 'TSArrayType' || type?.type === 'TSTupleType' || (name !== undefined && (name.name === 'Array' || name.name === 'ReadonlyArray') && !this.binds(name, name.name));
    }

    isNative(callee: Node, names: readonly string[]): callee is ESTree.MemberExpression {
        return callee?.type === 'MemberExpression' && names.includes(Node.key(callee) ?? '') && this.isArray(callee.object);
    }

    // --- [TREE]

    children(node: ESTree.Node): readonly ESTree.Node[] {
        return (this.source.visitorKeys[node.type] ?? []).flatMap((key): unknown => Reflect.get(node, key)).filter(Node.isNode);
    }

    has(node: ESTree.Node, matches: (child: ESTree.Node) => boolean, enters: (child: ESTree.Node) => boolean = () => true): boolean {
        return matches(node) || this.children(node).some((child) => enters(child) && this.has(child, matches, enters));
    }

    all(node: ESTree.Node, matches: (child: ESTree.Node) => boolean, enters: (child: ESTree.Node) => boolean = () => true): readonly ESTree.Node[] {
        return [
            ...[node].filter(matches),
            ...this.children(node)
                .filter(enters)
                .flatMap((child) => this.all(child, matches, enters)),
        ];
    }

    equal(left: ESTree.Node, right: ESTree.Node): boolean {
        const ours = this.source.getTokens(left);
        const theirs = this.source.getTokens(right);
        return ours.length === theirs.length && ours.every(({ type, value }, position) => theirs[position]?.type === type && theirs[position].value === value);
    }

    isSuspended(node: ESTree.Node): boolean {
        return (!Node.isScoped(node) && this.has(node, Node.is('ThisExpression', 'Super'), (child) => !Node.isScoped(child))) || (!Node.isCallable(node) && this.has(node, Node.is('AwaitExpression', 'YieldExpression'), (child) => !Node.isCallable(child)));
    }

    // --- [HOST_MODULES]

    builtin(node: Node): { readonly source: string; readonly name: string } | undefined {
        const imported = (value: Node) => {
            const { type, node: specifier } = this.definition(value?.type === 'MemberExpression' ? this.origin(value.object) : value) ?? {};
            const declaration = type === 'ImportBinding' ? Node.as(specifier?.parent, 'ImportDeclaration') : undefined;
            const direct = value?.type === 'Identifier' && specifier?.type === 'ImportSpecifier' && specifier.importKind !== 'type' ? Node.name(specifier.imported) : undefined;
            const name = specifier?.type === 'ImportSpecifier' || value?.type !== 'MemberExpression' ? direct : Node.key(value);
            return declaration === undefined || declaration.importKind === 'type' || name === undefined ? undefined : { source: declaration.source.value, name };
        };
        const callee = this.origin(node);
        const member = imported(callee);
        const namespace = member === undefined && callee?.type === 'MemberExpression' ? imported(this.origin(callee.object)) : undefined;
        const specifier = (member ?? namespace)?.source;
        const source = specifier !== undefined && isBuiltin(specifier) ? specifier.replace(/^node:/v, '') : undefined;
        const promises = source === 'fs' && namespace?.name === 'promises';
        const name = member?.name ?? (promises || (source === 'timers/promises' && namespace?.name === 'scheduler') ? Node.key(callee) : undefined);
        return name !== undefined && source !== undefined ? { source: promises ? 'fs/promises' : source, name } : undefined;
    }

    isUrl(node: Node): boolean {
        const value = this.origin(node);
        const member = this.builtin(value);
        return this.isGlobal(value, 'URL') || (member?.source === 'url' && member.name === 'URL');
    }

    urlInput(node: Node): readonly ESTree.Argument[] | undefined {
        const call = Node.as(node, 'NewExpression', 'CallExpression');
        const constructor = call?.type === 'NewExpression' ? call.callee : Node.receiver(call, 'parse');
        return this.isUrl(constructor) ? call?.arguments : undefined;
    }

    // --- [EFFECT_MODULES]

    get imports(): readonly Import[] {
        this.#imports ??= this.source.ast.body
            .filter((statement) => statement.type === 'ImportDeclaration')
            .filter(({ source }) => FAMILY.test(source.value))
            .flatMap((declaration) => {
                const source = declaration.source.value;
                const file = source.slice(source.lastIndexOf('/') + 1);
                return this.source.getDeclaredVariables(declaration).flatMap((variable) => {
                    const specifier = variable.defs[0]?.node;
                    const named = Node.as(specifier, 'ImportSpecifier');
                    return specifier === undefined ? [] : [{ declaration, module: MODULE.test(file) ? file : '', name: named && Node.name(named.imported), source, specifier, typeOnly: declaration.importKind === 'type' || named?.importKind === 'type', variable }];
                });
            });
        return this.#imports;
    }

    get runsEffect(): boolean {
        return this.imports.some(({ typeOnly, variable }) => !typeOnly && variable.references.length > 0);
    }

    get #effectMembers() {
        const read = (source: string, module: string, node: ESTree.Node): readonly [ESTree.Node, Member] => {
            const owner = Node.owner(node, 'TSQualifiedName', 'left') ?? Node.owner(node, 'MemberExpression', 'object');
            const name = Node.key(owner);
            return owner !== undefined && module === '' && name !== undefined && MODULE.test(name) ? read(source, name, owner) : [name === undefined ? node : (owner ?? node), { module, name: name ?? '', source }];
        };
        const nodes = (): ReadonlyMap<ESTree.Node, Member> =>
            new Map(
                this.imports.flatMap(({ module, name, source, variable }) =>
                    variable.references.map(({ identifier }): readonly [ESTree.Node, Member] => (name === undefined || (module === '' && MODULE.test(name)) ? read(source, name ?? module, identifier) : [identifier, { module: source === 'effect' ? 'Function' : module, name, source }])),
                ),
            );
        const found = this.#members?.nodes ?? nodes();
        this.#members ??= { nodes: found, modules: Map.groupBy(found, ([, { module }]) => module) };
        return this.#members;
    }

    member(node: Node): Member | undefined {
        return node === null || node === undefined ? undefined : this.#effectMembers.nodes.get(node);
    }

    is(node: Node, selector: Selector): boolean {
        const { module = '', name = '' } = this.member(node) ?? {};
        const rows: Readonly<Record<string, readonly string[] | RegExp | undefined>> = selector;
        const names = rows[module];
        return names instanceof RegExp ? names.test(name) : names?.includes(name) === true;
    }

    members(selector: Selector): readonly ESTree.Node[] {
        return Object.keys(selector)
            .flatMap((module) => this.#effectMembers.modules.get(module) ?? [])
            .flatMap(([node]) => (this.is(node, selector) ? [node] : []));
    }

    // --- [PIPES]

    steps(node: Node): readonly ESTree.Node[] {
        const call = Node.as(node, 'CallExpression');
        const isFunction = this.is(call?.callee, { Function: ['pipe'] });
        const subject = isFunction ? undefined : Node.receiver(call, 'pipe');
        return call !== undefined && (isFunction || subject !== undefined) ? [...(subject === undefined ? [] : [subject]), ...call.arguments] : [];
    }

    result(node: ESTree.Node): ESTree.Node {
        return node.parent !== null && this.steps(node.parent).at(-1) === node ? this.result(node.parent) : node;
    }

    calls(module: string, name: string): readonly ESTree.Node[] {
        return (this.#effectMembers.modules.get(module) ?? []).flatMap(([node, member]) => (member.name === name ? [this.applied(node)?.node ?? node] : []));
    }

    #apply(node: ESTree.Node, given: ESTree.Node, subject?: ESTree.Node, rest: readonly ESTree.Node[] = []): Step {
        const callee = this.origin(given) ?? given;
        const partial = subject === undefined || subject.type === 'SpreadElement' || rest.length > 0 ? undefined : Node.as(callee, 'CallExpression');
        return { node, callee: partial === undefined ? callee : (this.origin(partial.callee) ?? partial.callee), subject, rest: partial?.arguments ?? rest };
    }

    #called(node: ESTree.CallExpression): Step {
        const { callee, arguments: given } = node;
        const isChained = callee.type === 'MemberExpression' && Node.key(callee) !== 'pipe' && this.member(callee) === undefined;
        return isChained ? { node, callee, subject: callee.object, rest: given } : this.#apply(node, callee, given[0], given.slice(1));
    }

    #stage(node: Node): Step | undefined {
        const stages = this.steps(node?.parent);
        const subject = node === null || node === undefined ? undefined : stages[stages.indexOf(node) - 1];
        return node === null || node === undefined || subject === undefined ? undefined : this.#apply(node, node, subject);
    }

    made(node: Node): Step | undefined {
        const origin = this.steps(node).at(-1) ?? this.origin(node);
        const own = Node.match<Step>(origin, { CallExpression: (call) => this.#called(call) }) ?? (origin && { node: origin, callee: origin, rest: [] });
        return this.#stage(node) ?? (origin === node ? own : this.made(origin));
    }

    applied(callee: ESTree.Node): Step | undefined {
        const call = Node.call(callee);
        const outer = Node.call(call);
        return this.made(outer?.arguments.length === 1 && outer.arguments[0]?.type !== 'SpreadElement' ? outer : (call ?? callee));
    }

    next(node: ESTree.Node): Step | undefined {
        const { parent } = node;
        const { call = Node.as(parent, 'CallExpression') } = Node.access(node);
        const stages = this.steps(call);
        const position = stages.indexOf(node);
        const following = position === -1 ? undefined : stages[position + 1];
        const read = call && this.#called(call);
        const outer = position === -1 || parent === null ? undefined : this.next(parent);
        return following === undefined ? (outer ?? (read?.subject === node ? read : undefined)) : this.#apply(following, following, node);
    }

    fold<A>(node: Node, module: string, unknown: A, read: (step: Step & { readonly name: string }, previous: () => A, again: (value: Node) => A) => A): A {
        return Node.acyclic<A>(unknown, (value, again) => {
            const step = this.made(value);
            const member = this.member(step?.callee);
            return step === undefined || member?.module !== module ? unknown : read({ ...step, name: member.name }, () => again(step.subject), again);
        })(node);
    }

    isInjected(node: ESTree.Node): boolean {
        const callable = Node.closest(node, Node.isCallable);
        const variable = this.variable(Node.as(callable, 'FunctionDeclaration')?.id) ?? (callable && this.bound(callable));
        return callable !== undefined && ([callable, ...this.reads(variable)].some((site) => Node.key(site.parent) === 'func' && Node.key(Node.owner(Node.owner(site.parent, 'ObjectExpression', 'properties'), 'CallExpression', 'arguments')?.callee) === 'executeScript') || this.isInjected(callable));
    }

    get runs(): readonly ESTree.Node[] {
        const held = this.members({ ManagedRuntime: ['make'] })
            .flatMap((member) => this.uses(Node.call(member) ?? member))
            .flatMap((use) => Node.owner(use, 'MemberExpression', 'object') ?? [])
            .filter((member) => RUNNERS.Effect.test(Node.key(member) ?? '') && Node.call(member) !== undefined);
        const direct = this.members(RUNNERS)
            .flatMap((member) => (this.member(member)?.name.endsWith('With') === true ? this.uses(member).flatMap((use) => Node.call(use) ?? []) : [member]))
            .flatMap((runner) => this.uses(runner))
            .filter((use) => Node.call(use) !== undefined || this.steps(use.parent).indexOf(use) > 0);
        return [...direct, ...held];
    }

    isIndefinite(duration: Node): boolean {
        const value = this.value(duration)?.value;
        return value === Infinity || value === 'Infinity' || this.is(this.origin(duration), { Duration: ['infinity'] });
    }

    canCancel(node: ESTree.Node): boolean {
        const result = this.result(node);
        const race = Node.argument(result, 1);
        const reversed = race !== undefined && this.is(this.origin(race.callee), RACES) ? { node: race, callee: race.callee, rest: race.arguments.slice(0, 1) } : undefined;
        const { node: outer, callee, rest: [option] = [] } = this.next(node) ?? reversed ?? {};
        const operation = this.member(this.origin(callee));
        const name = operation?.module === 'Effect' ? operation.name : '';
        const peer = this.made(option);
        const isOpen = this.is(peer?.callee, { Effect: ['never'] }) || (this.is(peer?.callee, { Effect: ['sleep'] }) && this.isIndefinite(peer?.subject));
        const races = this.is(this.origin(callee), RACES);
        return (
            (TIMEOUTS.has(name) && !this.isIndefinite(name === 'timeoutOrElse' ? this.property(option, 'duration') : option)) ||
            (races && peer !== undefined && !isOpen && (name !== 'race' || !this.is(peer.callee, FAILS))) ||
            (outer !== undefined && (TIMEOUTS.has(name) || races || COMPOSES_EFFECT.has(name)) && this.canCancel(outer))
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const UNARY: Partial<Record<ESTree.UnaryOperator, (inner: Static | undefined) => Static | undefined>> = {
    '-': (inner) => (typeof inner?.value === 'number' || typeof inner?.value === 'bigint' ? { value: -inner.value } : undefined),
    '!': (inner) => inner && { value: [undefined, null, false, '', 0, 0n, Number.NaN].includes(inner.value) },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Program };
