import { Array, Graph, Number, Option, Order, pipe, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const NAME = String.raw`"[^"]+"|[\w$\-.]+`;
const DEFINITION = new RegExp(String.raw`^define (?<internal>(?:internal|private) )?(?<result>[^\n@]*)@(?<name>${NAME})\((?<parameters>[^\n]*?)(?: !dbg (?<scope>!\d+))? \{\n`, 'gmv');
const DELIMITER = /"[^"]*"|(?<open>[\(<\[\{])|(?<close>[\)>\]\}])|(?<gap>, | (?!addrspace\())/gv;
const BY_VALUE = /^byval\((?<type>.+)\)$/v;
const LAYOUT = '"call layout"';
const ALLOCATION = /^ +value\.(?<callee>\d+)\.(?<slot>\d+)\[(?<bytes>\d+)\]:/gmv;
const VALUE_LIMIT = 128;
const CALL = new RegExp(String.raw`\bcall\b[^\n@]*@(?<callee>${NAME})\(`, 'gv');
const BLOCK = new RegExp(String.raw`^(?=(?:${NAME}):)`, 'mv');
const HEADER = new RegExp(String.raw`^(?<block>${NAME}):`, 'gmv');
const LABEL = new RegExp(String.raw`^(?:${NAME})(?=:)`, 'v');
const INSTRUCTION = /^ {2}(?!%"bound |[^\n]*@llvm\.(?:assume|dbg|lifetime|experimental\.noalias))\S/gmv;
const TARGET = new RegExp(String.raw`\blabel %(?<target>${NAME})`, 'gv');
const PLACE = /!dbg (?<at>!\d+)/v;
const REPEAT = /!llvm\.loop (?<loop>!\d+)/v;
const LOOP = /^(?<loop>!\d+) = distinct !\{(?<parts>[^\}]+)\}$/gmv;
const SOURCE = /^(?<file>!\d+) = !DIFile\(filename: "(?<path>[^"]+)"/gmv;
const SCOPE = /^(?<scope>!\d+) = (?:distinct )?!DI(?:Subprogram|LexicalBlock\w*)\([^\n]*? file: (?<file>!\d+)(?:, line: (?<line>\d+))?/gmv;
const LOCATION = /^(?<at>!\d+) = (?:distinct )?!DILocation\(line: (?<line>\d+), (?:column: \d+, )?scope: (?<scope>!\d+)(?:, inlinedAt: (?<caller>!\d+))?/gmv;
const COUNTED = new RegExp(String.raw`^Determining loop execution counts for: @(${NAME})\n`, 'mv');
const NEST = /^ *(?:Parallel )?Loop at depth (?<depth>\d+) containing: (?<members>[^\n]+)$/gmv;
const MEMBER = new RegExp(String.raw`%(?<block>${NAME})(?:<header>)?(?<latch><latch>)?`, 'gv');
const LIMIT = new RegExp(String.raw`^Loop %(?<header>${NAME}): max backedge-taken count is (?<repeats>\d+)$`, 'gmv');
const EXTREMUM_DECLARATION = /^declare [^\n]*@(?:llvm\.[su](?:max|min)|air\.(?:max|min)\.[su])\.(?:v\d+)?i\d+\([^\n]*\n/gmv;
const EXTREMUM = /@air\.(?<side>max|min)\.(?<sign>[su])\.(?=(?:v\d+)?i\d+\()/gv;
const CLAMP = /^ *%(?<result>\S+) = (?:tail )?call (?<type>i\d+) @air\.clamp\.(?<sign>[su])\.i\d+\((?<value>[^,]+), (?<least>[^,]+), \S+ (?<most>[^\)]+)\)/gmv;
const CHOICE = /^ *%(?<result>[\w$\-.]+) = select i1 (?<test>[^,]+), (?<type>i(?:8|16|32|64)) (?<one>[^*,]+), i\d+ (?<other>[^\n*,]+)/gmv;
const NATIVE = /@llvm\.[su](?:max|min)\.(?:v(?<lanes>\d+))?(?<element>i\d+)(?=\()/gv;
const EXTENT = /^ *%\S+ = (?:tail )?call i32 @air\.get_(?:array_size|depth|height|width)_(?!texture_buffer)[^\n]*$/gmv;
const TEXTURE_EXTENT = 32_768;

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
    valueLimit: VALUE_LIMIT,
    native: (air: string): string => {
        const text = air
            .replaceAll(EXTREMUM_DECLARATION, '')
            .replaceAll(CLAMP, '  %"bound $<result>" = call $<type> @llvm.$<sign>max.$<type>($<value>, $<least>)\n  %$<result> = call $<type> @llvm.$<sign>min.$<type>($<type> %"bound $<result>", $<type> $<most>)')
            .replaceAll(
                CHOICE,
                [
                    '  %"bound $<result>" = select i1 $<test>, $<type> $<one>, $<type> $<other>',
                    '  %"bound most $<result>" = call $<type> @llvm.umax.$<type>($<type> $<one>, $<type> $<other>)',
                    '  %"bound least $<result>" = call $<type> @llvm.umin.$<type>($<type> $<one>, $<type> $<other>)',
                    '  %"bound raised $<result>" = call $<type> @llvm.umax.$<type>($<type> %"bound $<result>", $<type> %"bound least $<result>")',
                    '  %$<result> = call $<type> @llvm.umin.$<type>($<type> %"bound raised $<result>", $<type> %"bound most $<result>")',
                ].join('\n'),
            )
            .replaceAll(EXTREMUM, '@llvm.$<sign>$<side>.')
            .replaceAll(EXTENT, `$&, !range !{i32 0, i32 ${TEXTURE_EXTENT + 1}}`);
        const declarations = Array.fromIterable(text.matchAll(NATIVE)).map(([name, lanes, element]) => pipe(lanes === undefined ? element : `<${lanes} x ${element}>`, (type) => `declare ${type} ${name}(${type}, ${type})\n`));
        const slots = groups(air, DEFINITION).flatMap(allocations);
        return [text, ...Array.dedupe(declarations), ...(slots.length > 0 ? [`define private void @${LAYOUT}() {`, ...slots, '  ret void', '}'] : [])].join('\n');
    },
    inspect: (air: string, counts: string, ceiling: number) => {
        const files = new Map(groups(air, SOURCE).map(({ file, path }) => [file, path]));
        const scopes = new Map(groups(air, SCOPE).map(({ scope, file, line }) => [scope, { path: files.get(file), line }]));
        const locations = new Map(groups(air, LOCATION).map(({ at, line, scope, caller }) => [at, { path: scopes.get(scope)?.path, line, caller }]));
        const origins = new Map(groups(air, LOOP).map(({ loop, parts = '' }) => [loop, parts.split(', ').find((part) => locations.has(part))]));
        const counted = counts.split(COUNTED);
        const reports = Array.chunksOf(counted.slice(1), 2);
        const sizes = Map.groupBy(groups(reports.find(([name]) => name === LAYOUT)?.[1] ?? '', ALLOCATION), ({ callee }) => globalThis.Number(callee));
        const loops = new Map(
            reports.map(([name, limits = ''], index) => {
                const repeats = new Map(groups(limits, LIMIT).map(({ header, repeats: most }) => [header, globalThis.Number(most) + 1]));
                const nested = groups(counted[2 * index] ?? '', NEST).map(({ depth, members = '' }) => {
                    const held = groups(members, MEMBER);
                    const header = held[0]?.['block'];
                    return { depth: globalThis.Number(depth), header, latches: new Set(held.filter(({ latch }) => latch !== undefined).map(({ block }) => block)), blocks: new Set(held.map(({ block }) => block)), rounds: repeats.get(header) ?? Infinity };
                });
                return [name, nested] as const;
            }),
        );
        const functions = Array.fromIterable(air.matchAll(DEFINITION))
            .filter((match) => match.groups?.['name'] !== LAYOUT)
            .map((match) => {
                const { name = '', internal, scope } = match.groups ?? {};
                const start = match.index + match[0].length;
                const end = air.indexOf('\n}', start - 1);
                const body = air.slice(start, end + 1);
                return {
                    name,
                    exported: internal === undefined,
                    place: scopes.get(scope),
                    loops: loops.get(name) ?? [{ depth: 1, header: undefined, latches: new Set(), blocks: new Set([undefined, ...groups(body, HEADER).map(({ block }) => block)]), rounds: Infinity }],
                    blocks: body
                        .split(BLOCK)
                        .map((text) => ({
                            label: LABEL.exec(text)?.[0],
                            size: [...text.matchAll(INSTRUCTION)].length,
                            calls: groups(text, CALL).flatMap(({ callee }) => Array.fromNullishOr(callee)),
                            targets: groups(text, TARGET).map(Struct.get('target')),
                            at: PLACE.exec(text)?.groups?.['at'],
                            repeats: origins.get(REPEAT.exec(text)?.groups?.['loop']),
                        })),
                };
            });
        const indices = new Map(functions.map(({ name }, index) => [name, index]));
        const edges = functions.flatMap(({ blocks }, source) => Array.dedupe(blocks.flatMap(Struct.get('calls'))).flatMap((callee) => Array.fromNullishOr(indices.get(callee)).map((target) => ({ source, target }))));
        const graph = Graph.fromSnapshot({ type: 'directed', nodes: functions.map((data, index) => ({ index, data })), edges: edges.map((edge, index) => ({ ...edge, data: undefined, index })) });
        const oversized = functions.flatMap(({ exported, place }, index) => {
            const values = sizes.get(index) ?? [];
            const returned = globalThis.Number(values.find(({ slot }) => slot === '0')?.['bytes'] ?? 0);
            const parameters = Number.sumAll(values.map(({ bytes }) => globalThis.Number(bytes))) - returned;
            return (!exported || Graph.inDegree(graph, index) > 0) && Math.max(parameters, returned) > VALUE_LIMIT ? [{ ...place, parameters, returned }] : [];
        });
        const components = Graph.stronglyConnectedComponents(graph);
        const component = new Map(components.flatMap((members, index) => members.map((member) => [member, index] as const)));
        const totals = new Map<number, number>();
        const total = (index: number): number => totals.getOrInsertComputed(index, () => longest(index));
        const called = (caller: number, calls: readonly string[]) => calls.flatMap((callee) => Array.fromNullishOr(indices.get(callee))).filter((target) => component.get(target) !== component.get(caller));
        const folded = new Map<(typeof functions)[number]['loops'][number], number>();
        const longest = (index: number, loop?: (typeof functions)[number]['loops'][number]): number => {
            const { blocks = [], loops: nested = [] } = functions[index] ?? {};
            const within = blocks.filter(({ label }) => loop?.blocks.has(label) ?? true);
            const inner = nested.filter(({ depth, header }) => depth === (loop?.depth ?? 0) + 1 && (loop?.blocks.has(header) ?? true));
            const holder = new Map(inner.flatMap((held) => [...held.blocks].map((block) => [block, held] as const)));
            const steps = [
                ...inner.map((held) => ({ key: held.header, instructions: folded.getOrInsertComputed(held, () => held.rounds * longest(index, held)), blocks: within.filter(({ label }) => held.blocks.has(label)) })),
                ...within.filter(({ label }) => !holder.has(label)).map((block) => ({ key: block.label, instructions: block.size + Number.sumAll(called(index, block.calls).map(total)), blocks: [block] })),
            ];
            const places = new Map(steps.map(({ key }, at) => [key, at]));
            const followed = steps.flatMap(({ key, blocks: own }, source) =>
                Array.dedupe(own.flatMap(Struct.get('targets')).map((target) => (holder.has(target) ? holder.get(target)?.header : target)))
                    .filter((target) => target !== key && target !== loop?.header)
                    .flatMap((target) => Array.fromNullishOr(places.get(target)).map((at) => ({ source, target: at }))),
            );
            const flow = Graph.fromSnapshot({ type: 'directed', nodes: steps.map((data, at) => ({ index: at, data })), edges: followed.map((edge, at) => ({ ...edge, data: undefined, index: at })) });
            const onward = Graph.stronglyConnectedComponents(flow).reduceRight((known, members) => {
                const past = members.flatMap((member) => Graph.successors(flow, member)).reduce((most, next) => Math.max(most, known.get(next) ?? 0), 0);
                const own = members.length > 1 ? Infinity : Number.sumAll(members.map((member) => steps[member]?.instructions ?? 0));
                return members.reduce((held, member) => held.set(member, own + past), known);
            }, new Map<number, number>());
            return onward.values().reduce((most, instructions) => Math.max(most, instructions), 0);
        };
        const entries = functions.flatMap(({ name, exported }, index) => (exported ? [{ name, instructions: total(index), reached: new Set(Graph.indices(Graph.dfs(graph, { start: [index] }))) }] : []));
        const excess = functions.flatMap(({ blocks, loops: nested, place }, index) => {
            const inherited = (within: typeof blocks) => called(index, within.flatMap(Struct.get('calls'))).some((callee) => total(callee) > ceiling);
            const whole = total(index);
            const heavy = nested.map((loop) => ({ loop, within: blocks.filter(({ label }) => loop.blocks.has(label)), instructions: folded.get(loop) ?? whole })).filter(({ instructions }) => instructions > ceiling);
            const causes = heavy
                .filter(({ loop, within }) => !inherited(within) && !heavy.some(({ loop: inner }) => inner.depth > loop.depth && loop.blocks.has(inner.header)))
                .map(({ loop, within, instructions }) => {
                    const start = within.find(({ label, repeats }) => repeats !== undefined && loop.latches.has(label))?.repeats ?? within.find(({ label }) => label === loop.header)?.at;
                    const frames = Array.unfold(start, (held) => Option.fromNullishOr(locations.get(held)).pipe(Option.map((frame) => [frame, frame.caller] as const)));
                    return { ...(frames.find(({ path }) => path !== frames[0]?.path) ?? frames[0]), instructions, rounds: loop.rounds };
                });
            const stopped = Array.match(
                entries.filter(({ reached }) => reached.has(index)),
                { onEmpty: () => ({ name: functions[index]?.name ?? '', instructions: whole }), onNonEmpty: (roots) => Array.max(roots, Order.mapInput(Order.Number, Struct.get('instructions'))) },
            );
            const rows = heavy.length > 0 || inherited(blocks) || whole <= ceiling ? causes : [{ ...place, instructions: whole, rounds: 1 }];
            return rows.map((row) => ({ ...row, entry: { name: stopped.name, instructions: stopped.instructions } }));
        });
        return { recursive: components.filter(([first, ...rest]) => first !== undefined && (rest.length > 0 || Graph.hasEdge(graph, first, first))).flatMap(([first = 0]) => Array.fromNullishOr(functions[first]?.place)), excess, oversized };
    },
    counting: ['-S', '-passes=function(lowerswitch,fix-irreducible,instnamer,print<loops>,print<scalar-evolution>,print<stack-safety-local>)', '-scalar-evolution-classify-expressions=0', '-o', '-', '-'],
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Air };
