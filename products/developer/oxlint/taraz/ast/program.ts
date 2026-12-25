import { isBuiltin } from 'node:module';
import type { Definition, ESTree, Reference, Scope, SourceCode, Variable } from '@oxlint/plugins';
import { Nodes, type Site } from '#/ast/nodes';

// --- [VALUES] --------------------------------------------------------------------------

const CONSTANTS = [
    ['Infinity', { value: Infinity }],
    ['undefined', { value: undefined }],
] as const;
const FAMILY = /^(?:effect|@effect\/[^\/]+)(?:\/|$)/v;
const MODULE = /^[A-Z]/v;
const ARRAY_COPIES = new Set(['concat', 'filter', 'flat', 'flatMap', 'map', 'slice', 'toReversed', 'toSorted', 'toSpliced', 'with']);
const ARRAY_BUILDERS = [['empty', 'make'], ['copy', 'getSomes', 'reverse'], ['filter', 'filterMap', 'flatMap', 'makeBy', 'map', 'range', 'sort'], ['sortWith']];
const TIMEOUTS = new Set(['timeout', 'timeoutOption', 'timeoutOrElse']);
const RUNNERS = { Effect: /^run(?:Callback|Fork|(?:Promise|Sync)(?:Exit)?)(?:With)?$/v };
const RACES = { Effect: ['race', 'raceFirst'] };
const FAILS = { Effect: ['die', 'fail', 'failCause', 'interrupt'] };
const COMPOSES_EFFECT = new Set(['andThen', 'as', 'asVoid', 'catch', 'catchCause', 'catchTag', 'ensuring', 'flatMap', 'map', 'mapBoth', 'mapError', 'onExit', 'provide', 'scoped', 'tap', 'tapError', 'withSpan']);

// --- [TYPES] ---------------------------------------------------------------------------

type Member = { readonly module: string; readonly name: string; readonly source: string };
type Selector = Readonly<Record<string, readonly string[] | RegExp>>;
type Import = { readonly declaration: ESTree.ImportDeclaration; readonly module: string; readonly name: string | undefined; readonly source: string; readonly specifier: ESTree.Node; readonly typeOnly: boolean; readonly variable: Variable };
type Static = { readonly value: string | number | bigint | boolean | null | undefined };
type Step = { readonly node: ESTree.Node; readonly callee: ESTree.Node; readonly subject: ESTree.Node | undefined; readonly rest: readonly ESTree.Node[] };

class Program {
    static readonly #held = new WeakMap<SourceCode['ast'], Program>();
    static readonly of = (source: SourceCode): Program => Program.#held.getOrInsertComputed(source.ast, () => new Program(source));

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

    variable(held: Site | Variable): Variable | undefined {
        return held === null || held === undefined || 'defs' in held ? (held ?? undefined) : this.#named.get(held);
    }

    definition(held: Site | Variable): Definition | undefined {
        const defs = this.variable(held)?.defs;
        return defs?.find(({ node }) => node.type !== 'TSTypeAliasDeclaration' && node.type !== 'TSInterfaceDeclaration') ?? defs?.[0];
    }

    parameter(node: Site): { readonly callable: ESTree.Function | ESTree.ArrowFunctionExpression; readonly position: number } | undefined {
        const definition = this.definition(node);
        return definition?.type === 'Parameter' && Nodes.isCallable(definition.node) ? { callable: definition.node, position: definition.node.params.indexOf(definition.name) } : undefined;
    }

    lookup(from: ESTree.Node | Scope | null, name: string): Variable | undefined {
        const scope = from === null || 'through' in from ? from : this.source.getScope(from);
        return scope === null ? undefined : (scope.set.get(name) ?? this.lookup(scope.upper, name));
    }

    binds(from: ESTree.Node | Scope, name: string): boolean {
        return (this.lookup(from, name)?.defs.length ?? 0) > 0;
    }

    reads(held: Site | Variable): readonly ESTree.Node[] {
        return (this.variable(held)?.references ?? []).filter(({ init }) => !init).map(({ identifier }) => identifier);
    }

    isFixed(held: Site | Variable): boolean {
        return this.variable(held)?.references.every((reference) => reference.init || !reference.isWrite()) === true;
    }

    isGlobal(node: Site, name: string): boolean {
        const isNamed = (identifier: Site, global: string): boolean => identifier?.type === 'Identifier' && identifier.name === global && (this.variable(identifier)?.defs.length ?? 0) === 0;
        return isNamed(node, name) || (node?.type === 'MemberExpression' && Nodes.key(node) === name && ['globalThis', 'window'].some((host) => isNamed(node.object, host)));
    }

    globals(names: ReadonlySet<string>): readonly ESTree.Node[] {
        return this.#referenced
            .values()
            .filter(({ identifier, resolved }) => names.has(identifier.name) && (resolved?.defs.length ?? 0) === 0)
            .map(({ identifier }) => identifier)
            .toArray();
    }

    references(within: ESTree.Node): readonly Reference[] {
        return this.#referenced
            .values()
            .filter(({ identifier }) => Nodes.contains(within, identifier))
            .toArray();
    }

    isClosed(node: ESTree.Node): boolean {
        return !this.isSuspended(node) && this.references(node).every(({ resolved }) => resolved === null || Program.isModuleLevel(resolved) || resolved.identifiers.every((identifier) => Nodes.contains(node, identifier)));
    }

    isUnread(callable: ESTree.Function | ESTree.ArrowFunctionExpression): boolean {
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
        const held = Nodes.constant(this.definition(node)?.node);
        return held?.id.type === 'Identifier' ? (held.init ?? undefined) : undefined;
    }

    bound(init: Site): Variable | undefined {
        const declarator = Nodes.owner(init, 'VariableDeclarator', 'init');
        return Nodes.constant(declarator)?.id.type === 'Identifier' ? this.variable(declarator?.id) : undefined;
    }

    origin(node: Site, mode: 'value' | 'unescaped' = 'value', seen: ReadonlySet<ESTree.Node> = new Set()): ESTree.Node | undefined {
        const unwrapped = node === null || node === undefined ? undefined : Nodes.unwrap(node);
        const held = unwrapped === undefined || seen.has(unwrapped) ? undefined : unwrapped;
        const isShared = mode === 'unescaped' && this.reads(held).some((read) => read !== held);
        const initializer = held === undefined || isShared ? undefined : this.initializer(held);
        return held === undefined || initializer === undefined ? held : this.origin(initializer, mode, new Set([...seen, held]));
    }

    uses(node: ESTree.Node): readonly ESTree.Node[] {
        const wrapper = Nodes.as(node.parent, 'TSAsExpression', 'TSSatisfiesExpression', 'TSNonNullExpression', 'TSInstantiationExpression');
        const declarator = Nodes.owner(node, 'VariableDeclarator', 'init');
        const isAlias = declarator?.id.type === 'Identifier' && declarator.parent.type === 'VariableDeclaration' && (declarator.parent.kind === 'const' || declarator.parent.kind === 'let');
        const variable = isAlias ? this.variable(declarator.id) : Nodes.as(node, 'FunctionDeclaration')?.id;
        return [node, ...(wrapper?.expression === node ? this.uses(wrapper) : []), ...(this.isFixed(variable) ? this.reads(variable).flatMap((read) => this.uses(read)) : [])];
    }

    value(node: Site, seen: ReadonlySet<ESTree.Node> = new Set()): Static | undefined {
        const held = node === null || node === undefined ? undefined : Nodes.unwrap(node);
        const read = (source: Site) => (held === undefined || seen.has(held) ? undefined : this.value(source, new Set([...seen, held])));
        const known = Nodes.match<Static | undefined>(held, {
            Literal: (literal) => ('regex' in literal ? undefined : { value: literal.value }),
            TemplateLiteral: ({ expressions, quasis: [only] }) => (expressions.length === 0 && typeof only?.value.cooked === 'string' ? { value: only.value.cooked } : undefined),
            UnaryExpression: ({ operator, argument }) => UNARY[operator]?.(read(argument)),
            Identifier: (name) => read(this.initializer(name)),
        });
        return known ?? CONSTANTS.find(([name]) => this.isGlobal(held, name))?.[1] ?? (Nodes.key(held) === 'POSITIVE_INFINITY' && held?.type === 'MemberExpression' && this.isGlobal(held.object, 'Number') ? { value: Infinity } : undefined);
    }

    key(node: ESTree.Node): string | undefined {
        const keyed = Nodes.as(node, 'MemberExpression', 'MethodDefinition', 'Property', 'PropertyDefinition');
        const value = keyed?.computed === true ? this.value(keyed.type === 'MemberExpression' ? keyed.property : keyed.key) : undefined;
        return Nodes.key(node) ?? (value === undefined ? undefined : String(value.value));
    }

    same(left: ESTree.Node, right: ESTree.Node): boolean {
        const value = this.value(left);
        const other = value === undefined ? undefined : this.value(right);
        return this.equal(left, right) || (value !== undefined && other !== undefined && Object.is(value.value, other.value));
    }

    property(node: Site, name: string, seen: ReadonlySet<ESTree.Node> = new Set()): ESTree.Node | null | undefined {
        const object = this.origin(node, 'unescaped');
        const fields = object?.type === 'ObjectExpression' && !seen.has(object) ? object.properties : undefined;
        const isAbsent = fields !== undefined || node === null || node === undefined || this.value(node) !== undefined;
        const read = (field: ESTree.ObjectExpression['properties'][number]) => {
            const key = Nodes.key(field);
            const supplied = key === name && field.type === 'Property' && field.kind === 'init' ? field.value : undefined;
            const own = key === undefined || key === name || Nodes.isPrototype(field) ? supplied : null;
            return field.type === 'SpreadElement' ? this.property(field.argument, name, new Set([...seen, field.parent])) : own;
        };
        return (fields ?? []).reduceRight<ESTree.Node | null | undefined>((later, field) => (later === null ? read(field) : later), isAbsent ? null : undefined);
    }

    annotation(node: Site): ESTree.TSType | undefined {
        return Nodes.annotation(this.definition(node)?.name);
    }

    isArray(node: ESTree.Node, mode: 'array' | 'fresh' = 'array'): boolean {
        const subject = Nodes.unwrap(node);
        const origin = this.origin(subject);
        const initial = origin === subject || (origin !== undefined && origin.range[1] <= subject.range[0]) ? origin : undefined;
        const awaited = Nodes.as(initial, 'AwaitExpression');
        const value = awaited === undefined ? initial : Nodes.unwrap(awaited.argument);
        const construction = Nodes.as(value, 'CallExpression', 'NewExpression');
        const callee = construction?.callee;
        const method = Nodes.key(callee) ?? '';
        const member = this.member(callee);
        const input = construction?.arguments[0];
        const arity = member?.module === 'Array' && construction?.type === 'CallExpression' ? construction.arguments.length : -1;
        const built = ARRAY_BUILDERS.findIndex((names) => names.includes(member?.name ?? ''));
        const isOwned = input?.type === 'NewExpression' && ['Set', 'Map'].some((name) => this.isGlobal(input.callee, name));
        const receiver = Nodes.as(callee, 'MemberExpression')?.object;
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
        const type = Nodes.mutable(annotation);
        const name = Nodes.as(Nodes.as(type, 'TSTypeReference')?.typeName, 'Identifier');
        return type?.type === 'TSArrayType' || type?.type === 'TSTupleType' || (name !== undefined && (name.name === 'Array' || name.name === 'ReadonlyArray') && !this.binds(name, name.name));
    }

    isNative(callee: Site, names: ReadonlySet<string>): callee is ESTree.MemberExpression {
        return callee?.type === 'MemberExpression' && names.has(Nodes.key(callee) ?? '') && this.isArray(callee.object);
    }

    // --- [TREE]

    children(node: ESTree.Node): readonly ESTree.Node[] {
        return (this.source.visitorKeys[node.type] ?? []).flatMap((key): unknown => Reflect.get(node, key)).filter(Nodes.isNode);
    }

    has(node: ESTree.Node, matches: (held: ESTree.Node) => boolean, enters: (child: ESTree.Node) => boolean = () => true): boolean {
        return matches(node) || this.children(node).some((child) => enters(child) && this.has(child, matches, enters));
    }

    all(node: ESTree.Node, matches: (held: ESTree.Node) => boolean, enters: (child: ESTree.Node) => boolean = () => true): readonly ESTree.Node[] {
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
        return (!Nodes.isScoped(node) && this.has(node, Nodes.is('ThisExpression', 'Super'), (child) => !Nodes.isScoped(child))) || (!Nodes.isCallable(node) && this.has(node, Nodes.is('AwaitExpression', 'YieldExpression'), (child) => !Nodes.isCallable(child)));
    }

    // --- [HOST_MODULES]

    builtin(node: Site): { readonly source: string; readonly name: string } | undefined {
        const imported = (held: Site) => {
            const { type, node: specifier } = this.definition(held?.type === 'MemberExpression' ? this.origin(held.object) : held) ?? {};
            const declaration = type === 'ImportBinding' ? Nodes.as(specifier?.parent, 'ImportDeclaration') : undefined;
            const direct = held?.type === 'Identifier' && specifier?.type === 'ImportSpecifier' && specifier.importKind !== 'type' ? Nodes.name(specifier.imported) : undefined;
            const name = specifier?.type === 'ImportSpecifier' || held?.type !== 'MemberExpression' ? direct : Nodes.key(held);
            return declaration === undefined || declaration.importKind === 'type' || name === undefined ? undefined : { source: declaration.source.value, name };
        };
        const callee = this.origin(node);
        const member = imported(callee);
        const namespace = member === undefined && callee?.type === 'MemberExpression' ? imported(this.origin(callee.object)) : undefined;
        const specifier = (member ?? namespace)?.source;
        const source = specifier !== undefined && isBuiltin(specifier) ? specifier.replace(/^node:/v, '') : undefined;
        const promises = source === 'fs' && namespace?.name === 'promises';
        const name = member?.name ?? (promises || (source === 'timers/promises' && namespace?.name === 'scheduler') ? Nodes.key(callee) : undefined);
        return name !== undefined && source !== undefined ? { source: promises ? 'fs/promises' : source, name } : undefined;
    }

    isUrl(node: Site): boolean {
        const value = this.origin(node);
        const member = this.builtin(value);
        return this.isGlobal(value, 'URL') || (member?.source === 'url' && member.name === 'URL');
    }

    urlInput(node: Site): readonly ESTree.Argument[] | undefined {
        const call = Nodes.as(node, 'NewExpression', 'CallExpression');
        const constructor = call?.type === 'NewExpression' ? call.callee : Nodes.receiver(call, 'parse');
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
                    const named = Nodes.as(specifier, 'ImportSpecifier');
                    return specifier === undefined ? [] : [{ declaration, module: MODULE.test(file) ? file : '', name: named && Nodes.name(named.imported), source, specifier, typeOnly: declaration.importKind === 'type' || named?.importKind === 'type', variable }];
                });
            });
        return this.#imports;
    }

    get runsEffect(): boolean {
        return this.imports.some(({ typeOnly, variable }) => !typeOnly && variable.references.length > 0);
    }

    get #effectMembers() {
        const read = (source: string, module: string, node: ESTree.Node): readonly [ESTree.Node, Member] => {
            const owner = Nodes.owner(node, 'TSQualifiedName', 'left') ?? Nodes.owner(node, 'MemberExpression', 'object');
            const name = Nodes.key(owner);
            return owner !== undefined && module === '' && name !== undefined && MODULE.test(name) ? read(source, name, owner) : [name === undefined ? node : (owner ?? node), { module, name: name ?? '', source }];
        };
        const nodes = (): ReadonlyMap<ESTree.Node, Member> =>
            new Map(
                this.imports.flatMap(({ module, name, source, variable }) =>
                    variable.references.map(({ identifier }): readonly [ESTree.Node, Member] => (name === undefined || (module === '' && MODULE.test(name)) ? read(source, name ?? module, identifier) : [identifier, { module: source === 'effect' ? 'Function' : module, name, source }])),
                ),
            );
        const held = this.#members?.nodes ?? nodes();
        this.#members ??= { nodes: held, modules: Map.groupBy(held, ([, { module }]) => module) };
        return this.#members;
    }

    member(node: Site): Member | undefined {
        return node === null || node === undefined ? undefined : this.#effectMembers.nodes.get(node);
    }

    is(node: Site, selector: Selector): boolean {
        const { module = '', name = '' } = this.member(node) ?? {};
        const names = selector[module];
        return names instanceof RegExp ? names.test(name) : names?.includes(name) === true;
    }

    members(selector: Selector): readonly ESTree.Node[] {
        return Object.keys(selector)
            .flatMap((module) => this.#effectMembers.modules.get(module) ?? [])
            .flatMap(([node]) => (this.is(node, selector) ? [node] : []));
    }

    // --- [PIPES]

    steps(node: Site): readonly ESTree.Node[] {
        const call = Nodes.as(node, 'CallExpression');
        const isFunction = this.is(call?.callee, { Function: ['pipe'] });
        const subject = isFunction ? undefined : Nodes.receiver(call, 'pipe');
        return call !== undefined && (isFunction || subject !== undefined) ? [...(subject === undefined ? [] : [subject]), ...call.arguments] : [];
    }

    result(node: ESTree.Node): ESTree.Node {
        return node.parent !== null && this.steps(node.parent).at(-1) === node ? this.result(node.parent) : node;
    }

    calls(selector: Selector): readonly ESTree.Node[] {
        return this.members(selector).map((member) => this.applied(member)?.node ?? member);
    }

    #chained(node: Site): Step | undefined {
        const callee = Nodes.as(Nodes.as(node, 'CallExpression')?.callee, 'MemberExpression');
        return node?.type === 'CallExpression' && callee !== undefined && Nodes.key(callee) !== 'pipe' && this.member(callee) === undefined ? { node, callee, subject: callee.object, rest: node.arguments } : undefined;
    }

    applied(callee: ESTree.Node): Step | undefined {
        const node = Nodes.call(callee) ?? callee;
        const steps = this.steps(node.parent);
        const subject = steps[steps.indexOf(node) - 1];
        const direct = node.type === 'CallExpression' ? { node, callee, subject: node.arguments[0], rest: node.arguments.slice(1) } : undefined;
        return subject === undefined ? (curried(direct?.subject !== undefined && direct.rest.length === 0 ? Nodes.call(node) : undefined) ?? direct) : step(node, subject);
    }

    method(node: ESTree.Node, names: ReadonlySet<string>): Step | undefined {
        const called = this.#chained(node);
        return names.has(Nodes.key(called?.callee) ?? '') ? called : undefined;
    }

    next(node: ESTree.Node): Step | undefined {
        const { parent } = node;
        const member = Nodes.owner(node, 'MemberExpression', 'object');
        const steps = this.steps(member === undefined ? parent : member.parent);
        const position = steps.indexOf(node);
        const following = position === -1 ? undefined : steps[position + 1];
        const call = Nodes.as(parent, 'CallExpression');
        const direct = call?.arguments[0] === node ? (curried(call) ?? { node: call, callee: call.callee, subject: node, rest: call.arguments.slice(1) }) : this.#chained(Nodes.call(member));
        const outer = position !== -1 && parent !== null ? this.next(parent) : direct;
        return following === undefined ? outer : step(following, node);
    }

    fold<A>(stages: readonly Site[], module: string, unknown: A, read: (stage: { readonly name: string; readonly args: readonly ESTree.Argument[]; readonly rest: readonly ESTree.Argument[]; readonly previous: () => A; readonly again: (held: Site) => A }) => A, seen: ReadonlySet<ESTree.Node> = new Set()): A {
        const [first, ...others] = stages;
        const start = this.origin(first);
        const again = (held: readonly Site[]): A => this.fold(held, module, unknown, read, new Set([...seen, ...(start === undefined ? [] : [start])]));
        const apply = (stage: Site, prior?: A): A => {
            const member = this.member(Nodes.head(stage));
            const args = Nodes.as(stage, 'CallExpression')?.arguments ?? [];
            return member?.module === module ? read({ name: member.name, args, rest: prior === undefined ? args.slice(1) : args, previous: () => prior ?? again([args[0]]), again: (held) => again([held]) }) : unknown;
        };
        const steps = this.steps(start);
        return start === undefined || seen.has(start) ? unknown : others.reduce<A>((prior, stage) => apply(this.origin(stage), prior), steps.length === 0 ? apply(start) : again(steps));
    }

    get runs(): readonly ESTree.Node[] {
        return this.members(RUNNERS)
            .flatMap((member) => (this.member(member)?.name.endsWith('With') === true ? this.uses(member).flatMap((use) => Nodes.call(use) ?? []) : [member]))
            .flatMap((runner) => this.uses(runner))
            .filter((use) => Nodes.call(use) !== undefined || this.steps(use.parent).indexOf(use) > 0);
    }

    isIndefinite(duration: Site): boolean {
        const value = this.value(duration)?.value;
        return value === Infinity || value === 'Infinity' || this.is(this.origin(duration), { Duration: ['infinity'] });
    }

    canCancel(node: ESTree.Node): boolean {
        const result = this.result(node);
        const race = Nodes.as(result.parent, 'CallExpression');
        const reversed = race?.arguments[1] === result && this.is(this.origin(race.callee), RACES) ? { node: race, callee: race.callee, rest: race.arguments.slice(0, 1) } : undefined;
        const next = this.next(node) ?? reversed;
        const callee = this.origin(next?.callee);
        const operation = this.member(Nodes.head(callee));
        const name = operation?.module === 'Effect' ? operation.name : '';
        const option = callee?.type === 'CallExpression' ? callee.arguments[0] : next?.rest[0];
        const peer = this.origin(option);
        const head = Nodes.head(peer);
        const isOpen = this.is(head, { Effect: ['never'] }) || (peer?.type === 'CallExpression' && this.is(head, { Effect: ['sleep'] }) && this.isIndefinite(peer.arguments[0]));
        const races = this.is(Nodes.head(callee), RACES);
        return (
            (TIMEOUTS.has(name) && !this.isIndefinite(name === 'timeoutOrElse' ? this.property(option, 'duration') : option)) ||
            (races && peer !== undefined && !isOpen && (name !== 'race' || !this.is(head, FAILS))) ||
            (next !== undefined && (TIMEOUTS.has(name) || races || COMPOSES_EFFECT.has(name)) && this.canCancel(next.node))
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const UNARY: Partial<Record<ESTree.UnaryOperator, (inner: Static | undefined) => Static | undefined>> = {
    '-': (inner) => (typeof inner?.value === 'number' || typeof inner?.value === 'bigint' ? { value: -inner.value } : undefined),
    '!': (inner) => inner && { value: [undefined, null, false, '', 0, 0n, Number.NaN].includes(inner.value) },
};

const step = (node: ESTree.Node, subject: ESTree.Node): Step => (node.type === 'CallExpression' ? { node, callee: node.callee, subject, rest: node.arguments } : { node, callee: node, subject, rest: [] });

const curried = (node: ESTree.CallExpression | undefined): Step | undefined => {
    const inner = Nodes.as(node?.callee, 'CallExpression');
    const [subject, ...others] = node?.arguments ?? [];
    return node === undefined || inner === undefined || subject === undefined || subject.type === 'SpreadElement' || others.length > 0 ? undefined : { node, callee: inner.callee, subject, rest: inner.arguments };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Program, type Selector };
