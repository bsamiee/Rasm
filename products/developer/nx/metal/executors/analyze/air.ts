import { isAbsolute, join } from 'node:path';
import { Array, Graph, Number, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const VALUE_LIMIT = 128;

const NAME = String.raw`"[^"]+"|[\w$\-.]+`;
const ALLOCATION = /^ +value\.(?<callee>\d+)\.(?<slot>\d+)\[(?<bytes>\d+)\]:/gmv;
const BY_VALUE = /^byval\((?<type>.+)\)$/v;
const CALL = new RegExp(String.raw`\bcall\b[^\n@]*@(?<callee>${NAME})\(`, 'gv');
const DEFINITION = new RegExp(String.raw`^define (?<internal>(?:internal|private) )?(?<result>[^\n@]*)@(?<name>${NAME})\((?<parameters>[^\n]*) \{\n`, 'gmv');
const DELIMITER = /"[^"]*"|(?<open>[\(<\[\{])|(?<close>[\)>\]\}])|(?<gap>, | (?!addrspace\())/gv;
const SCOPE = /^(?<scope>!\d+) = (?:distinct )?!DI(?:Subprogram|LexicalBlock\w*)\([^\n]*? file: (?<file>!\d+)(?:, line: (?<line>\d+))?/gmv;
const SOURCE = /^(?<file>!\d+) = !DIFile\(filename: "(?<path>[^"]+)"(?:, directory: "(?<directory>[^"]*)")?/gmv;

// --- [OPERATIONS] ----------------------------------------------------------------------

const groups = (text: string, pattern: RegExp) => Array.fromIterable(text.matchAll(pattern)).map((match) => match.groups ?? {});

const allocations = ({ result = '', parameters = '' }: Readonly<Record<string, string>>, callee: number) => {
    const signature = `${result.trim()}, ${parameters}`;
    const [, words] = Array.mapAccum(signature.matchAll(DELIMITER), { depth: 0, start: 0, slot: 0 }, ({ depth, start, slot }, { index, groups: { open, close, gap } = {} }) => {
        const level = depth + globalThis.Number(open !== undefined) - globalThis.Number(close !== undefined);
        const cut = depth === 0 && (gap !== undefined || level < 0);
        return [{ depth: level, start: cut ? index + (gap?.length ?? 1) : start, slot: slot + globalThis.Number(cut && gap === ', ') }, cut && index > start ? [{ slot, word: signature.slice(start, index) }] : []] as const;
    });
    return Map.groupBy(words.flat(), Struct.get('slot'))
        .values()
        .filter(Array.isArrayNonEmpty)
        .flatMap((tokens) => {
            const [{ slot, word }] = tokens;
            const type = slot === 0 ? Array.lastNonEmpty(tokens).word : (tokens.find(({ word: token }) => BY_VALUE.test(token))?.word.replace(BY_VALUE, '$<type>') ?? word);
            return type === 'void' || type === '...' ? [] : [`  %value.${callee}.${slot} = alloca ${type}`];
        })
        .toArray();
};

const Air = {
    passes: ['-S', '-passes=function(print<stack-safety-local>)', '-o', '/dev/null', '-'],
    valueLimit: VALUE_LIMIT,

    layout: (air: string) => {
        const slots = groups(air, DEFINITION).flatMap(allocations);
        return slots.length > 0 ? [air, 'define private void @"call layout"() {', ...slots, '  ret void', '}'].join('\n') : air;
    },

    inspect: (air: string, stack: string) => {
        const files = new Map(groups(air, SOURCE).map(({ file, path = '', directory = '' }) => [file, isAbsolute(path) ? path : join(directory, path)]));
        const scopes = new Map(groups(air, SCOPE).map(({ scope, file, line }) => [scope, { path: files.get(file), line }]));
        const sizes = Map.groupBy(groups(stack, ALLOCATION), ({ callee }) => globalThis.Number(callee));
        const functions = Array.fromIterable(air.matchAll(DEFINITION)).map((match) => {
            const { name = '', internal } = match.groups ?? {};
            const scope = / !dbg (?<scope>!\d+)/v.exec(match[0])?.groups?.['scope'];
            const start = match.index + match[0].length;
            const body = air.slice(start, air.indexOf('\n}', start - 1));
            const calls = groups(body, CALL).flatMap(({ callee }) => Array.fromNullishOr(callee));
            return { name, exported: internal === undefined, place: scopes.get(scope), calls };
        });
        const indices = new Map(functions.map(({ name }, index) => [name, index]));
        const edges = functions.flatMap(({ calls }, source) => Array.dedupe(calls).flatMap((callee) => Array.fromNullishOr(indices.get(callee)).map((target) => ({ source, target }))));
        const graph = Graph.fromSnapshot({ type: 'directed', nodes: functions.map((data, index) => ({ index, data })), edges: edges.map((edge, index) => ({ ...edge, data: undefined, index })) });
        const oversized = functions.flatMap(({ exported, place }, index) => {
            const values = sizes.get(index) ?? [];
            const returned = globalThis.Number(values.find(({ slot }) => slot === '0')?.['bytes'] ?? 0);
            const parameters = Number.sumAll(values.map(({ bytes }) => globalThis.Number(bytes))) - returned;
            return (!exported || Graph.inDegree(graph, index) > 0) && Math.max(parameters, returned) > VALUE_LIMIT ? [{ ...place, parameters, returned }] : [];
        });
        const components = Graph.stronglyConnectedComponents(graph);
        const recursive = components
            .filter(Array.isArrayNonEmpty)
            .filter(([first, ...rest]) => rest.length > 0 || Graph.hasEdge(graph, first, first))
            .map((component) => component.map((index) => functions[index]?.place).find((place) => place !== undefined) ?? {});
        return { recursive, oversized };
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Air };
