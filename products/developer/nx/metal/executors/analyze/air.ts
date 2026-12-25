import { Array, Graph, Number, Option, Order, pipe, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const NAME = String.raw`"[^"]+"|[\w$\-.]+`;
const DEFINITION = new RegExp(String.raw`^define (?<internal>internal )?[^@]*@(?<name>${NAME})\([^\n]*?(?: !dbg (?<scope>!\d+))? \{\n(?<body>[\s\S]+?)^\}`, 'gmv');
const CALL = new RegExp(String.raw`\bcall\b[^\n@]*@(?<callee>${NAME})\(`, 'gv');
const BLOCK = new RegExp(String.raw`^(?=(?:${NAME}):)`, 'mv');
const HEADER = new RegExp(String.raw`^(?<block>${NAME}):`, 'gmv');
const LABEL = new RegExp(String.raw`^(?:${NAME})(?=:)`, 'v');
const INSTRUCTION = /^ {2}(?!%"bound |[^\n]*@llvm\.(?:assume|dbg|lifetime|experimental\.noalias))\S/gmv;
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

const Air = {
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
        return [text, ...Array.dedupe(declarations)].join('\n');
    },
    inspect: (air: string, counts: string, ceiling: number) => {
        const files = new Map(groups(air, SOURCE).map(({ file, path }) => [file, path]));
        const scopes = new Map(groups(air, SCOPE).map(({ scope, file, line }) => [scope, { path: files.get(file), line }]));
        const locations = new Map(groups(air, LOCATION).map(({ at, line, scope, caller }) => [at, { path: scopes.get(scope)?.path, line, caller }]));
        const origins = new Map(groups(air, LOOP).map(({ loop, parts = '' }) => [loop, parts.split(', ').find((part) => locations.has(part))]));
        const counted = counts.split(COUNTED);
        const loops = new Map(
            Array.chunksOf(counted.slice(1), 2).map(([name, limits = ''], index) => {
                const repeats = new Map(groups(limits, LIMIT).map(({ header, repeats: most }) => [header, globalThis.Number(most) + 1]));
                const nested = groups(counted[2 * index] ?? '', NEST).map(({ depth, members = '' }) => {
                    const held = groups(members, MEMBER);
                    const header = held[0]?.['block'];
                    return { depth: globalThis.Number(depth), header, latches: new Set(held.filter(({ latch }) => latch !== undefined).map(({ block }) => block)), blocks: new Set(held.map(({ block }) => block)), rounds: repeats.get(header) ?? Infinity };
                });
                return [name, nested] as const;
            }),
        );
        const functions = groups(air, DEFINITION).map(({ name = '', internal, scope, body = '' }) => ({
            name,
            exported: internal === undefined,
            place: scopes.get(scope),
            loops: loops.get(name) ?? [{ depth: 1, header: undefined, latches: new Set(), blocks: new Set([undefined, ...groups(body, HEADER).map(({ block }) => block)]), rounds: Infinity }],
            blocks: body.split(BLOCK).map((text) => ({ label: LABEL.exec(text)?.[0], size: [...text.matchAll(INSTRUCTION)].length, calls: groups(text, CALL).flatMap(({ callee }) => Array.fromNullishOr(callee)), at: PLACE.exec(text)?.groups?.['at'], repeats: origins.get(REPEAT.exec(text)?.groups?.['loop']) })),
        }));
        const indices = new Map(functions.map(({ name }, index) => [name, index]));
        const edges = functions.flatMap(({ blocks }, source) => Array.dedupe(blocks.flatMap(Struct.get('calls'))).flatMap((callee) => Array.fromNullishOr(indices.get(callee)).map((target) => ({ source, target }))));
        const graph = Graph.fromSnapshot({ type: 'directed', nodes: functions.map((data, index) => ({ index, data })), edges: edges.map((edge, index) => ({ ...edge, data: undefined, index })) });
        const components = Graph.stronglyConnectedComponents(graph);
        const component = new Map(components.flatMap((members, index) => members.map((member) => [member, index] as const)));
        const totals = new Map<number, number>();
        const total = (index: number): number => totals.getOrInsertComputed(index, () => work(index, functions[index]?.loops ?? []));
        const called = (caller: number, calls: readonly string[]) => calls.flatMap((callee) => Array.fromNullishOr(indices.get(callee))).filter((target) => component.get(target) !== component.get(caller));
        const work = (index: number, nested: (typeof functions)[number]['loops'], within = functions[index]?.blocks ?? []): number =>
            Number.sumAll(within.map(({ label, size, calls }) => (size + Number.sumAll(called(index, calls).map(total))) * Number.multiplyAll(nested.filter(({ blocks }) => blocks.has(label)).map(Struct.get('rounds')))));
        const excess = functions.flatMap(({ blocks, loops: nested, place }, index) => {
            const inherited = (within: typeof blocks) => called(index, within.flatMap(Struct.get('calls'))).some((callee) => total(callee) > ceiling);
            const heavy = nested
                .map((loop) =>
                    pipe(
                        blocks.filter(({ label }) => loop.blocks.has(label)),
                        (within) => ({
                            loop,
                            within,
                            instructions: work(
                                index,
                                nested.filter(({ depth }) => depth >= loop.depth),
                                within,
                            ),
                        }),
                    ),
                )
                .filter(({ instructions }) => instructions > ceiling);
            const causes = heavy
                .filter(({ loop, within }) => !inherited(within) && !heavy.some(({ loop: inner }) => inner.depth > loop.depth && loop.blocks.has(inner.header)))
                .map(({ loop, within, instructions }) => {
                    const start = within.find(({ label, repeats }) => repeats !== undefined && loop.latches.has(label))?.repeats ?? within.find(({ label }) => label === loop.header)?.at;
                    const frames = Array.unfold(start, (held) => Option.fromNullishOr(locations.get(held)).pipe(Option.map((frame) => [frame, frame.caller] as const)));
                    return { ...(frames.find(({ path }) => path !== frames[0]?.path) ?? frames[0]), instructions, rounds: loop.rounds };
                });
            return heavy.length > 0 || inherited(blocks) || total(index) <= ceiling ? causes : [{ ...place, instructions: total(index), rounds: 1 }];
        });
        return {
            recursive: components.filter(([first, ...rest]) => first !== undefined && (rest.length > 0 || Graph.hasEdge(graph, first, first))).flatMap(([first = 0]) => Array.fromNullishOr(functions[first]?.place)),
            excess,
            entries: functions.flatMap(({ name, exported, place }, index) => (exported ? [{ name, ...place, instructions: total(index) }] : [])).toSorted(Order.mapInput(Order.flip(Order.Number), Struct.get('instructions'))),
        };
    },
    counting: ['-S', '-passes=function(lowerswitch,fix-irreducible,print<loops>,print<scalar-evolution>)', '-scalar-evolution-classify-expressions=0', '-o', '-', '-'],
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Air };
