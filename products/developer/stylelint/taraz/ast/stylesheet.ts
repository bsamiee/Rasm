import { type LayerName, parse } from '@csstools/cascade-layer-name-parser';
import { type FunctionNode, isTokenNode, parseListOfComponentValues } from '@csstools/css-parser-algorithms';
import { isTokenString } from '@csstools/css-tokenizer';
import { parseFromTokens, parseFunctionParameters } from '@csstools/custom-function-parser';
import { parseCustomMediaFromTokens } from '@csstools/media-query-list-parser';
import { Array, Data, Function, HashSet, Option, Reducer, Struct } from 'effect';
import type { AtRule, ChildNode, Declaration, Root, Rule } from 'postcss';
import type { PostcssResult } from 'stylelint';
import { Nodes } from '#/ast/nodes';
import { Selector } from '#/ast/selector';
import { Value } from '#/ast/value';

// --- [TYPES] ---------------------------------------------------------------------------

class Stylesheet extends Data.Class<{ readonly root: Root; readonly nodes: readonly ChildNode[]; readonly revision: number }> {
    static readonly #held = new WeakMap<Root, Stylesheet>();
    static readonly #calls = Function.memoize(({ nodes }: Stylesheet) =>
        Map.groupBy(
            nodes.flatMap((node) => ((node.type === 'decl' && node.value.includes('(')) || (node.type === 'atrule' && node.params.includes('(')) ? [Value.of(node)] : [])).flatMap((value) => value.calls.map((call) => ({ value, call }))),
            ({ call }) => Value.callee(call),
        ),
    );
    static readonly #selectors = Function.memoize(({ rules }: Stylesheet) => Map.groupBy(rules, (rule) => Selector.of(rule).canonical));
    static readonly #registry = Function.memoize((sheet: Stylesheet): typeof registries.initialValue => {
        const registrations = Array.getSomes(sheet.at('property').map(Stylesheet.registration));
        const order = sheet.layerStatements.flatMap((atRule) => Stylesheet.layerNames(Value.of(atRule)).map((name) => Stylesheet.layerSteps(atRule, name).map(({ segments }) => segments)));
        return {
            customProperties: HashSet.fromIterable([...sheet.customProperties.filter((decl) => Option.isNone(Stylesheet.enclosingFunction(decl))).map(Nodes.property), ...registrations.flatMap(({ names }) => names)]),
            typedProperties: HashSet.fromIterable(registrations.flatMap(({ names, syntax }) => (syntax === undefined || syntax.text === '' || syntax.text === '*' ? [] : names))),
            customMedia: HashSet.fromIterable(Array.getSomes(sheet.at('custom-media').map((atRule) => Stylesheet.customMedia(Value.of(atRule)))).map((media) => media.getName())),
            containerTypes: HashSet.fromIterable(sheet.declared('container', 'container-type').flatMap((decl) => [...Value.of(decl).idents])),
            layers: HashSet.fromIterable(order.flatMap((steps) => steps.slice(1))),
            layerScopes: HashSet.fromIterable(order.flatMap((steps) => steps.slice(0, -1))),
        };
    });
    static readonly #references = Function.memoize((roots: readonly Root[]) => registries.combineAll(roots.map((root) => Stylesheet.of(root).registry)));

    readonly rules = this.nodes.filter((node) => node.type === 'rule');
    readonly #declarations = Map.groupBy(
        this.nodes.filter((node) => node.type === 'decl'),
        Nodes.property,
    );
    readonly #atRules = Map.groupBy(
        this.nodes.filter((node) => node.type === 'atrule'),
        ({ name }) => name.toLowerCase(),
    );
    readonly properties = [...this.#declarations];
    readonly isShadow = this.rules.some((rule) => rule.selector.includes(':') && Selector.of(rule).has(':host', ':host-context', '::slotted'));

    static of(root: Root, result?: Pick<PostcssResult['stylelint'], 'fixersData' | 'rangesOfComputedEditInfos'>): Stylesheet {
        const revision = Object.values(result?.fixersData ?? {}).reduce((total, count) => total + count, result?.rangesOfComputedEditInfos.length ?? 0);
        const held = Stylesheet.#held.get(root);
        const sheet = held?.revision === revision ? held : new Stylesheet({ root, nodes: Nodes.descendants(root), revision });
        Stylesheet.#held.set(root, sheet);
        return sheet;
    }

    // --- [INDEX]

    get registry(): typeof registries.initialValue {
        return Stylesheet.#registry(this);
    }

    resolve(references: readonly Root[]): Stylesheet['registry'] {
        return registries.combine(Stylesheet.#references(references), this.registry);
    }

    declared(...properties: readonly string[]): readonly Declaration[] {
        return properties.flatMap((property) => this.#declarations.get(property) ?? []);
    }

    get customProperties(): readonly Declaration[] {
        return this.properties.flatMap(([property, declarations]) => (property.startsWith('--') ? declarations : []));
    }

    at(...names: readonly string[]): readonly AtRule[] {
        return names.flatMap((name) => this.#atRules.get(name) ?? []);
    }

    get keyframes(): readonly AtRule[] {
        return [...this.#atRules.values()].flat().filter(Nodes.isKeyframes);
    }

    frames(decl: Declaration): readonly Declaration[] {
        const { idents } = Value.of(decl);
        return (/^animation(?:-name)?$/v.test(Nodes.property(decl)) ? this.keyframes : [])
            .filter(({ params }) => idents.has(params.trim().toLowerCase()))
            .flatMap(Nodes.descendants)
            .filter((node) => node.type === 'decl');
    }

    calls(...names: readonly string[]): readonly { readonly value: Value; readonly call: FunctionNode }[] {
        return names.flatMap((name) => Stylesheet.#calls(this).get(name) ?? []);
    }

    selecting(canonical: string): readonly Rule[] {
        return Stylesheet.#selectors(this).get(canonical) ?? [];
    }

    related(rule: Rule): { readonly element: readonly Rule[]; readonly enclosing: readonly Rule[] } {
        const chain = [rule, ...Nodes.ancestors(rule).filter((node) => node.type === 'rule')];
        const [refining, [own, ...outside]] = Array.span(chain, (entry) => Selector.of(entry).refines);
        const peers = (rules: readonly Rule[]): readonly Rule[] => rules.flatMap((entry) => this.selecting(Selector.of(entry).canonical));
        const element = new Set(peers([...refining, ...Array.fromNullishOr(own)]));
        return { element: [...element], enclosing: [...new Set(peers(outside)).difference(element)] };
    }

    // --- [MEDIA]

    static readonly customMedia = Function.memoize(({ nodes }: Value) => parsed(parseCustomMediaFromTokens(nodes.flatMap((node) => node.tokens()))));

    static readonly #features = Function.memoize((value: Value) => {
        const imported = Array.dropWhile(value.parts.slice(1), (part) => Value.isCall('layer', 'supports')(part) || Value.isIdent('layer')(part));
        return Nodes.isAt('custom-media')(value.node) ? Array.fromOption(Stylesheet.customMedia(value)).flatMap(Value.media) : Value.media(Nodes.isAt('import')(value.node) ? imported : value.nodes);
    });

    get mediaFeatures() {
        return [
            ...this.at('import', 'custom-media', 'media')
                .map(Value.of)
                .flatMap((value) => Stylesheet.#features(value).map((feature) => ({ value, feature }))),
            ...this.calls('media').flatMap(({ value, call }) => (value.node.type === 'decl' ? Value.media(call).map((feature) => ({ value, feature })) : [])),
        ];
    }

    // --- [TRANSITIONS]

    static transitions(declarations: readonly Declaration[]) {
        const slots = (property: string): readonly { readonly value: Value; readonly tokens: Value['nodes'] }[] =>
            Array.fromNullishOr(Nodes.winner(declarations, 'transition', property))
                .map(Value.of)
                .flatMap((value) => Value.split(value.nodes, 'comma').map((tokens) => ({ value, tokens })));
        const behaviors = slots('transition-behavior');
        return slots('transition-property').map(({ value, tokens }, index) => {
            const { tokens: behavior = [] } = behaviors[index % behaviors.length] ?? {};
            return { value, tokens, isDiscrete: behavior.some((token) => Value.isIdent('allow-discrete', 'inherit', 'revert', 'revert-layer')(token) || Value.isCall('attr', 'env', 'if', 'var')(token) || Value.isCustomCall(token)) };
        });
    }

    // --- [LAYERS]

    static readonly layerNames = Function.memoize(({ text }: Value): readonly LayerName[] => parse(text));

    get layerStatements(): readonly AtRule[] {
        return this.at('layer').filter((atRule) => atRule.nodes === undefined && Nodes.ancestors(atRule).every((ancestor) => ancestor.type === 'root' || (Nodes.isAt('layer')(ancestor) && ancestor.params.length > 0)));
    }

    static layerOf(node: AtRule | Declaration | Rule): LayerName | undefined {
        return Nodes.guards(node)
            .filter(Nodes.isAt('layer'))
            .flatMap((layer) => Stylesheet.layerNames(Value.of(layer)).slice(0, 1))
            .reduce<LayerName | undefined>((inner, outer) => (inner === undefined ? outer : outer.concat(inner)), undefined);
    }

    static layerSteps(atRule: AtRule, name: LayerName) {
        const parent = Stylesheet.layerOf(atRule);
        const steps = name.segments().map((_, index) => name.slice(0, index + 1));
        return Array.map(
            Array.prepend(
                steps.map((step) => parent?.concat(step) ?? step),
                parent,
            ),
            (layer) => ({ segments: layer?.segments() ?? [], label: layer?.name() ?? '' }),
        );
    }

    static isWithinLayer(node: Declaration | Rule, layers: readonly string[]): boolean {
        return layers.includes(Stylesheet.layerOf(node)?.segments()[0] ?? '');
    }

    // --- [REGISTRATIONS]

    static readonly signature = Function.memoize(({ nodes }: Value) => parsed(parseFromTokens(nodes.flatMap((node) => node.tokens()))));

    static enclosingFunction(node: AtRule | Declaration): Option.Option<AtRule> {
        return Array.findFirst(Nodes.guards(node), Nodes.isAt('function'));
    }

    static registration(property: AtRule): Option.Option<{ readonly names: readonly string[]; readonly syntax: { readonly text: string; readonly value: Value | undefined } | undefined; readonly initialValue: (Pick<Value, 'nodes'> & { readonly value: Value }) | undefined }> {
        const prelude = Value.of(property);
        const descriptors = Map.groupBy(Nodes.declarations(property), Nodes.property);
        const [syntax, initialValue] = ['syntax', 'initial-value'].map((name) => Array.fromNullishOr(descriptors.get(name)?.at(-1)).map(Value.of)[0]);
        const string = syntax?.nodes.find((item) => isTokenNode(item) && isTokenString(item.value));
        return property.nodes === undefined
            ? parsed(parseFunctionParameters([...prelude.nodes])).pipe(
                  Option.filter(({ length }) => length === 1),
                  Option.flatMap(Array.head),
                  Option.map((parameter) => ({ names: [parameter.getName()], syntax: { text: parameter.getParameterType(), value: undefined }, initialValue: parameter.colon === null ? undefined : { value: prelude, nodes: parseListOfComponentValues(parameter.defaultValue) } })),
              )
            : Option.some({ names: Array.getSomes(prelude.nodes.map(Value.dashed)).map(({ name }) => name), syntax: isTokenNode(string) && isTokenString(string.value) ? { text: string.value[4].value.trim(), value: syntax } : undefined, initialValue: initialValue && { value: initialValue, nodes: initialValue.nodes } });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const union = <A>(): Reducer.Reducer<HashSet.HashSet<A>> => Reducer.make<HashSet.HashSet<A>>(HashSet.union, HashSet.empty());

const registries = Struct.makeReducer({ customProperties: union<string>(), typedProperties: union<string>(), customMedia: union<string>(), containerTypes: union<string>(), layers: union<readonly string[]>(), layerScopes: union<readonly string[]>() });

const parsed = <A>(value: A | false): Option.Option<A> => Option.liftPredicate(value, (held): held is A => held !== false);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Stylesheet };
