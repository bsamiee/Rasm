import { type LayerName, parse } from '@csstools/cascade-layer-name-parser';
import type { ComponentValue, FunctionNode } from '@csstools/css-parser-algorithms';
import { isTokenComma } from '@csstools/css-tokenizer';
import { parseFromTokens } from '@csstools/custom-function-parser';
import { parseCustomMediaFromTokens } from '@csstools/media-query-list-parser';
import { Array, Data, Function, Number } from 'effect';
import type { AtRule, ChildNode, Declaration, Root, Rule } from 'postcss';
import type { PostcssResult } from 'stylelint';
import { Nodes } from '#/ast/nodes';
import { Selector } from '#/ast/selector';
import { Value } from '#/ast/value';

// --- [TYPES] ---------------------------------------------------------------------------

class Stylesheet extends Data.Class<{ readonly root: Root; readonly nodes: readonly ChildNode[]; readonly revision: number }> {
    static readonly #read = new WeakMap<Root, Stylesheet>();

    readonly rules = this.nodes.filter(Nodes.isRule);
    readonly keyframes = this.nodes.filter(Nodes.isKeyframes);
    readonly #frames = Map.groupBy(this.keyframes, ({ params }) => params.trim().toLowerCase());
    readonly declarations = this.nodes.filter(Nodes.isDeclaration);
    readonly properties = Map.groupBy(this.declarations, Nodes.property);
    readonly #atRules = Map.groupBy(this.nodes.filter(Nodes.isAtRule), ({ name }) => name.toLowerCase());
    readonly isShadow = this.rules.some((rule) => rule.selector.includes(':') && Selector.of(rule).has(':host', ':host-context', '::slotted'));

    static of(root: Root, result?: Pick<PostcssResult['stylelint'], 'fixersData' | 'rangesOfComputedEditInfos'>): Stylesheet {
        const revision = Number.sumAll([...Object.values(result?.fixersData ?? {}), result?.rangesOfComputedEditInfos.length ?? 0]);
        const prior = Stylesheet.#read.get(root);
        const sheet = prior?.revision === revision ? prior : new Stylesheet({ root, nodes: Nodes.descendants(root), revision });
        Stylesheet.#read.set(root, sheet);
        return sheet;
    }

    // --- [INDEX]

    static groups<A>(items: readonly A[], ...[key, ...inner]: readonly ((item: A) => unknown)[]): readonly Array.NonEmptyReadonlyArray<A>[] {
        return key === undefined ? [items].filter(Array.isReadonlyArrayNonEmpty) : [...Map.groupBy(items, key).values()].flatMap((group) => Stylesheet.groups(group, ...inner));
    }

    static readonly #calls = Function.memoize(({ nodes }: Stylesheet) => {
        const values = nodes.flatMap((node) => ((Nodes.isDeclaration(node) && node.value.includes('(')) || (Nodes.isAtRule(node) && node.params.includes('(')) ? [Value.of(node)] : []));
        return Map.groupBy(
            values.flatMap((value) => value.calls.map((call) => ({ value, call }))),
            ({ call }) => Value.callee(call),
        );
    });
    static readonly #selectors = Function.memoize(({ rules }: Stylesheet) => Map.groupBy(rules, (rule) => Selector.of(rule).canonical));
    static readonly #functions = Function.memoize((sheet: Stylesheet) =>
        sheet.at('function').flatMap((node) => {
            const signature = parseFromTokens(Value.tokens(Value.of(node).nodes));
            const parameters = new Set(signature === false ? [] : signature.parameters.map((parameter) => parameter.getName()));
            const body = Nodes.nestedDeclarations(node);
            return signature === false ? [] : [{ node, signature, name: signature.getName(), parameters, locals: parameters.union(new Set(body.filter(Nodes.isCustom).map(Nodes.property))), body, results: body.filter((decl) => Nodes.property(decl) === 'result') }];
        }),
    );

    at(...names: readonly string[]): readonly AtRule[] {
        return names.flatMap((name) => this.#atRules.get(name) ?? []);
    }

    declared(...properties: readonly string[]): readonly Declaration[] {
        return properties.flatMap((property) => this.properties.get(property) ?? []);
    }

    calls(...names: readonly string[]): readonly { readonly value: Value; readonly call: FunctionNode }[] {
        return names.flatMap((name) => Stylesheet.#calls(this).get(name) ?? []);
    }

    selecting(canonical: string): readonly Rule[] {
        return Stylesheet.#selectors(this).get(canonical) ?? [];
    }

    get functions() {
        return Stylesheet.#functions(this);
    }

    // --- [ELEMENTS]

    related(rule: Rule): { readonly element: readonly Rule[]; readonly enclosing: readonly Rule[] } {
        const [refining, [own, ...outside]] = Array.span([rule, ...Nodes.ancestors(rule).filter(Nodes.isRule)], (entry) => Selector.of(entry).refines);
        const peers = (rules: readonly Rule[]): ReadonlySet<Rule> => new Set(rules.flatMap((entry) => this.selecting(Selector.of(entry).canonical)));
        const element = peers([...refining, ...Array.fromNullishOr(own)]);
        return { element: [...element], enclosing: [...peers(outside).difference(element)] };
    }

    frames(decl: Declaration): readonly Declaration[] {
        const names = /^animation(?:-name)?$/v.test(Nodes.property(decl)) ? Value.of(decl).idents : [];
        return [...names].flatMap((name) => this.#frames.get(name) ?? []).flatMap(Nodes.nestedDeclarations);
    }

    // --- [MEDIA]

    static readonly customMedia = Function.memoize((sheet: Stylesheet) =>
        sheet.at('custom-media').flatMap((node) => {
            const definition = Stylesheet.#custom(Value.of(node));
            return definition === false ? [] : [{ node, name: definition.getName(), queries: definition.mediaQueryList ?? [], token: definition.getNameToken() }];
        }),
    );

    static readonly #custom = Function.memoize(({ nodes }: Value) => parseCustomMediaFromTokens(Value.tokens(nodes)));

    static readonly #features = Function.memoize((value: Value) => {
        const custom = Nodes.isAt('custom-media')(value.node) ? Stylesheet.#custom(value) : undefined;
        const queries = custom === false ? [] : custom?.mediaQueryList;
        const prelude = Nodes.isAt('import')(value.node) ? Array.dropWhile(value.parts.slice(1), (part) => Value.isCall('layer', 'supports')(part) || Value.isIdent('layer')(part)) : value.nodes;
        return Value.features(custom === undefined ? Value.media(prelude) : (queries ?? []));
    });

    get mediaFeatures() {
        const preludes = this.at('import', 'custom-media', 'media')
            .map(Value.of)
            .map((value) => ({ value, features: Stylesheet.#features(value) }));
        const calls = this.calls('media').flatMap(({ value, call }) => (Nodes.isDeclaration(value.node) ? [{ value, features: Value.features(Value.media(call)) }] : []));
        return [...preludes, ...calls].flatMap(({ value, features }) => features.map((feature) => ({ value, feature })));
    }

    // --- [TRANSITIONS]

    static #slots(nodes: readonly ComponentValue[]): readonly { readonly tokens: readonly ComponentValue[]; readonly slot: number }[] {
        return Value.split(nodes, isTokenComma).flatMap((item, slot) => {
            const tokens = Value.significant(item);
            const [first] = tokens;
            return tokens.length === 1 && Value.isCall('if')(first) ? Value.alternatives(first).flatMap((branch) => Stylesheet.#slots(branch).map((entry) => ({ ...entry, slot }))) : [{ tokens, slot }];
        });
    }

    static transitions(declarations: readonly Declaration[]) {
        const readValues = (property: string): readonly Value[] => Array.fromNullishOr(Nodes.winner(declarations, 'transition', property)).map(Value.of);
        const behaviors = readValues('transition-behavior').flatMap(({ nodes }) => Value.split(nodes, isTokenComma));
        return readValues('transition-property').flatMap((value) =>
            Stylesheet.#slots(value.nodes).map(({ tokens, slot }) => {
                const behavior = behaviors[slot % behaviors.length] ?? [];
                return { value, tokens, isDiscrete: behavior.some((token) => Value.isIdent('allow-discrete', 'inherit', 'revert', 'revert-layer')(token) || Value.isSubstitution(token)) };
            }),
        );
    }

    get transitions(): ReturnType<typeof Stylesheet.transitions> {
        const blocks = new Set(this.declared('transition', 'transition-property').flatMap(({ parent }) => Array.fromNullishOr(parent)));
        return [...blocks].flatMap((block) => Stylesheet.transitions(Nodes.declarations(block)));
    }

    // --- [LAYERS]

    static readonly layerNames = Function.memoize(({ text }: Value): readonly LayerName[] => parse(text));

    static layerOf(node: AtRule | Declaration | Rule): LayerName | undefined {
        return Nodes.guards(node)
            .filter(Nodes.isAt('layer'))
            .flatMap((layer) => Stylesheet.layerNames(Value.of(layer)).slice(0, 1))
            .reduce<LayerName | undefined>((inner, outer) => (inner === undefined ? outer : outer.concat(inner)), undefined);
    }

    static isWithinLayer(node: Declaration | Rule, layers: readonly string[]): boolean {
        return layers.includes(Stylesheet.layerOf(node)?.segments()[0] ?? '');
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Stylesheet };
