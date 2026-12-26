import { Array, Graph, Match, Number, Option, Order, pipe, String, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const NAME = globalThis.String.raw`"[^"]+"|[\w$\-.]+`;
const DEFINITION_HEADER = new RegExp(globalThis.String.raw`^define (?<internal>(?:internal|private) )?(?<returns>[^@\n]*)@(?<name>${NAME})\((?<tail>[^\n]*?)(?: !dbg (?<scope>!\d+))? \{\n`, 'mv');
const DATALAYOUT = /^target datalayout = "(?<layout>[^"]+)"$/mv;
const POINTER_LAYOUT = /\bp:(?<bits>\d+):(?<align>\d+)/v;
const VECTOR_LAYOUT = /\bv(?<bits>\d+):(?<align>\d+)/gv;
const TYPE_DEFINITION = new RegExp(globalThis.String.raw`^%(?<name>${NAME}) = type (?<body>.+)$`, 'gmv');
const LEADING_ATTRIBUTES =
    /^(?:(?:align \d+|available_externally|ccc|coldcc|dereferenceable(?:_or_null)?\(\d+\)|dso_local|fastcc|hidden|immarg|inreg|linkonce_odr|local_unnamed_addr|noalias|nocapture|nofpclass\([^\)]*\)|nofree|nonnull|noundef|protected|range\([^\)]*\)|readonly|returned|signext|spir_func|spir_kernel|unnamed_addr|weak_odr|writeonly|zeroext)\s+)*/v;
const BASE_TYPE = new RegExp(globalThis.String.raw`^(?:%(?:${NAME})|ptr|void|half|bfloat|float|double|fp128|i\d+)`, 'v');
const POINTER_SUFFIX = /^(?:(?:\s*addrspace\(\d+\))?\s*\*)+/v;
const OPAQUE_ADDRSPACE = /^\s+addrspace\(\d+\)/v;
const BYVAL_START = /\bbyval\(/v;
const OPAQUE_POINTER = /^ptr(?:\s+addrspace\(\d+\))?$/v;
const INTEGER_TYPE = /^i(?<bits>\d+)$/v;
const VECTOR_TYPE = /^<(?<count>\d+) x (?<element>.+)>$/v;
const ARRAY_TYPE = /^\[(?<count>\d+) x (?<element>.+)\]$/v;
const NAMED_TYPE = new RegExp(globalThis.String.raw`^%(?<name>${NAME})$`, 'v');
const DELIMITER_DELTA: Readonly<Record<string, number>> = { '{': 1, '<': 1, '[': 1, '(': 1, '}': -1, '>': -1, ']': -1, ')': -1 };
const SCALAR_LAYOUT: Readonly<Record<string, { readonly size: number; readonly align: number }>> = { void: { size: 0, align: 1 }, half: { size: 2, align: 2 }, bfloat: { size: 2, align: 2 }, float: { size: 4, align: 4 }, double: { size: 8, align: 8 }, fp128: { size: 16, align: 16 } };
const BY_VALUE_LIMIT = 128;
const CALL = new RegExp(globalThis.String.raw`\bcall\b[^\n@]*@(?<callee>${NAME})\(`, 'gv');
const BLOCK = new RegExp(globalThis.String.raw`^(?=(?:${NAME}):)`, 'mv');
const HEADER = new RegExp(globalThis.String.raw`^(?<block>${NAME}):`, 'gmv');
const LABEL = new RegExp(globalThis.String.raw`^(?:${NAME})(?=:)`, 'v');
const INSTRUCTION = /^ {2}(?!%"bound |[^\n]*@llvm\.(?:assume|dbg|lifetime|experimental\.noalias))\S/gmv;
const TARGET = new RegExp(globalThis.String.raw`\blabel %(?<target>${NAME})`, 'gv');
const PLACE = /!dbg (?<at>!\d+)/v;
const REPEAT = /!llvm\.loop (?<loop>!\d+)/v;
const LOOP = /^(?<loop>!\d+) = distinct !\{(?<parts>[^\}]+)\}$/gmv;
const SOURCE = /^(?<file>!\d+) = !DIFile\(filename: "(?<path>[^"]+)"/gmv;
const SCOPE = /^(?<scope>!\d+) = (?:distinct )?!DI(?:Subprogram|LexicalBlock\w*)\([^\n]*? file: (?<file>!\d+)(?:, line: (?<line>\d+))?/gmv;
const LOCATION = /^(?<at>!\d+) = (?:distinct )?!DILocation\(line: (?<line>\d+), (?:column: \d+, )?scope: (?<scope>!\d+)(?:, inlinedAt: (?<caller>!\d+))?/gmv;
const COUNTED = new RegExp(globalThis.String.raw`^Determining loop execution counts for: @(${NAME})\n`, 'mv');
const NEST = /^ *(?:Parallel )?Loop at depth (?<depth>\d+) containing: (?<members>[^\n]+)$/gmv;
const MEMBER = new RegExp(globalThis.String.raw`%(?<block>${NAME})(?:<header>)?(?<latch><latch>)?`, 'gv');
const LIMIT = new RegExp(globalThis.String.raw`^Loop %(?<header>${NAME}): max backedge-taken count is (?<repeats>\d+)$`, 'gmv');
const EXTREMUM_DECLARATION = /^declare [^\n]*@(?:llvm\.[su](?:max|min)|air\.(?:max|min)\.[su])\.(?:v\d+)?i\d+\([^\n]*\n/gmv;
const EXTREMUM = /@air\.(?<side>max|min)\.(?<sign>[su])\.(?=(?:v\d+)?i\d+\()/gv;
const CLAMP = /^ *%(?<result>\S+) = (?:tail )?call (?<type>i\d+) @air\.clamp\.(?<sign>[su])\.i\d+\((?<value>[^,]+), (?<least>[^,]+), \S+ (?<most>[^\)]+)\)/gmv;
const CHOICE = /^ *%(?<result>[\w$\-.]+) = select i1 (?<test>[^,]+), (?<type>i(?:8|16|32|64)) (?<one>[^*,]+), i\d+ (?<other>[^\n*,]+)/gmv;
const NATIVE = /@llvm\.[su](?:max|min)\.(?:v(?<lanes>\d+))?(?<element>i\d+)(?=\()/gv;
const EXTENT = /^ *%\S+ = (?:tail )?call i32 @air\.get_(?:array_size|depth|height|width)_(?!texture_buffer)[^\n]*$/gmv;
const TEXTURE_EXTENT = 32_768;

// --- [OPERATIONS] ----------------------------------------------------------------------

const groups = (text: string, pattern: RegExp) => Array.fromIterable(text.matchAll(pattern)).map((match) => match.groups ?? {});

const parseDefinitions = (air: string) =>
    air.split(/(?=^define )/mv).flatMap((chunk) => {
        const match = DEFINITION_HEADER.exec(chunk);
        const end = match === null ? -1 : chunk.indexOf('\n}', match[0].length - 1);
        const found = match?.groups;
        return match === null || end === -1 ? [] : [{ name: found?.['name'] ?? '', internal: found?.['internal'], returns: found?.['returns'] ?? '', tail: found?.['tail'] ?? '', scope: found?.['scope'], body: chunk.slice(match[0].length, end + 1) }];
    });
const alignUp = (value: number, alignment: number): number => Math.ceil(value / alignment) * alignment;
const nextPowerOfTwo = (value: number): number => 2 ** Math.ceil(Math.log2(Math.max(value, 1)));

const splitTopLevel = (text: string): readonly string[] => {
    const { parts, current } = [...text].reduce(
        (held, char) => {
            const nextQuoted = char === '"' ? !held.quoted : held.quoted;
            const delta = held.quoted ? 0 : (DELIMITER_DELTA[char] ?? 0);
            const atComma = !held.quoted && held.depth === 0 && char === ',';
            return { parts: atComma ? [...held.parts, held.current.trim()] : held.parts, current: atComma ? '' : `${held.current}${char}`, depth: held.depth + delta, quoted: nextQuoted };
        },
        { parts: Array.empty<string>(), current: '', depth: 0, quoted: false },
    );
    return [...parts, current.trim()].filter(String.isNonEmpty);
};

const scanBalanced = (text: string, includeClosing: (depth: number, started: boolean, char: string) => 'keep' | 'stop-after' | 'stop-before'): string =>
    [...text].reduce(
        ({ collected, depth, quoted, started, done }, char) => {
            const nextQuoted = !done && char === '"' ? !quoted : quoted;
            const delta = done || quoted ? 0 : (DELIMITER_DELTA[char] ?? 0);
            const nextDepth = depth + delta;
            const nextStarted = started || delta > 0;
            const step = done || quoted ? 'keep' : includeClosing(nextDepth, nextStarted, char);
            const nextCollected = !done && step !== 'stop-before' ? `${collected}${char}` : collected;
            return { collected: nextCollected, depth: nextDepth, quoted: nextQuoted, started: nextStarted, done: done || step !== 'keep' };
        },
        { collected: '', depth: 0, quoted: false, started: false, done: false },
    ).collected;

const extractType = (entry: string): string => {
    const stripped = entry.trim().replace(LEADING_ATTRIBUTES, '');
    const first = stripped[0] ?? '';
    const base = first === '{' || first === '[' || first === '<' ? scanBalanced(stripped, (depth, started) => (started && depth === 0 ? 'stop-after' : 'keep')) : (BASE_TYPE.exec(stripped)?.[0] ?? '');
    const rest = stripped.slice(base.length);
    const suffix = (base === 'ptr' ? OPAQUE_ADDRSPACE.exec(rest)?.[0] : POINTER_SUFFIX.exec(rest)?.[0]) ?? '';
    const after = rest.slice(suffix.length);
    const byval = suffix.length > 0 || base === 'ptr' ? BYVAL_START.exec(after) : null;
    const inner = byval === null ? undefined : scanBalanced(after.slice(byval.index + byval[0].length), (depth, _started, char) => (depth === -1 && char === ')' ? 'stop-before' : 'keep')).trim();
    return inner ?? `${base}${suffix}`;
};

const sizer = (air: string) => {
    const layout = DATALAYOUT.exec(air)?.groups?.['layout'] ?? '';
    const pointer = POINTER_LAYOUT.exec(layout)?.groups;
    const pointerLayout = { size: globalThis.Number(pointer?.['bits'] ?? 64) / 8, align: globalThis.Number(pointer?.['align'] ?? 64) / 8 };
    const vectorAligns = new Map(groups(layout, VECTOR_LAYOUT).map(({ bits, align }) => [globalThis.Number(bits), globalThis.Number(align) / 8] as const));
    const definitions = new Map(groups(air, TYPE_DEFINITION).map(({ name, body }) => [name, body?.trim() ?? ''] as const));
    const cache = new Map<string, { readonly size: number; readonly align: number }>();
    const measure = (raw: string, seen: ReadonlySet<string> = new Set()): { readonly size: number; readonly align: number } => {
        const type = raw.trim();
        const scalar = SCALAR_LAYOUT[type];
        return Match.value(type).pipe(
            Match.when(
                (value) => value.endsWith('*') || OPAQUE_POINTER.test(value),
                () => pointerLayout,
            ),
            Match.when(
                () => scalar !== undefined,
                () => scalar ?? { size: 0, align: 1 },
            ),
            Match.when(
                (value) => value.startsWith('<{') && value.endsWith('}>'),
                (value) => ({ size: Number.sumAll(splitTopLevel(value.slice(2, -2)).map((field) => measure(field, seen).size)), align: 1 }),
            ),
            Match.when(
                (value) => value.startsWith('{') && value.endsWith('}'),
                (value) => {
                    const { offset, align } = splitTopLevel(value.slice(1, -1)).reduce(
                        (held, field) => {
                            const item = measure(field, seen);
                            return { offset: alignUp(held.offset, item.align) + item.size, align: Math.max(held.align, item.align) };
                        },
                        { offset: 0, align: 1 },
                    );
                    return { size: alignUp(offset, align), align };
                },
            ),
            Match.orElse((value) =>
                Option.firstSomeOf([
                    Option.map(Option.fromNullishOr(INTEGER_TYPE.exec(value)?.groups?.['bits']), (bits) => {
                        const bytes = Math.ceil(globalThis.Number(bits) / 8);
                        return { size: bytes, align: Math.min(8, nextPowerOfTwo(bytes)) };
                    }),
                    Option.map(Option.fromNullishOr(VECTOR_TYPE.exec(value)?.groups), ({ count = '0', element = '' }) => {
                        const lanes = globalThis.Number(count);
                        const item = measure(element, seen);
                        const align = vectorAligns.get(lanes * item.size * 8) ?? nextPowerOfTwo(lanes) * item.size;
                        return { size: alignUp(lanes * item.size, align), align };
                    }),
                    Option.map(Option.fromNullishOr(ARRAY_TYPE.exec(value)?.groups), ({ count = '0', element = '' }) => {
                        const item = measure(element, seen);
                        return { size: globalThis.Number(count) * alignUp(item.size, item.align), align: item.align };
                    }),
                    Option.map(Option.fromNullishOr(NAMED_TYPE.exec(value)?.groups?.['name']), (name) => {
                        const body = definitions.get(name);
                        return seen.has(name) || body === undefined || body === 'opaque' ? { size: 0, align: 1 } : cache.getOrInsertComputed(name, () => measure(body, new Set([...seen, name])));
                    }),
                ]).pipe(Option.getOrElse(() => ({ size: 0, align: 1 }))),
            ),
        );
    };
    return (type: string) => measure(type).size;
};

const Air = {
    valueLimit: BY_VALUE_LIMIT,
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
        const sizeOf = sizer(air);
        const functions = parseDefinitions(air).map(({ name, internal, returns, tail, scope, body }) => ({
            name,
            exported: internal === undefined,
            place: scopes.get(scope),
            returned: sizeOf(extractType(returns)),
            parameters: Number.sumAll(splitTopLevel(scanBalanced(tail, (depth, _started, char) => (depth === -1 && char === ')' ? 'stop-before' : 'keep'))).map((parameter) => sizeOf(extractType(parameter)))),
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
        }));
        const indices = new Map(functions.map(({ name }, index) => [name, index]));
        const edges = functions.flatMap(({ blocks }, source) => Array.dedupe(blocks.flatMap(Struct.get('calls'))).flatMap((callee) => Array.fromNullishOr(indices.get(callee)).map((target) => ({ source, target }))));
        const calledFunctions = new Set(edges.map(Struct.get('target')));
        const graph = Graph.fromSnapshot({ type: 'directed', nodes: functions.map((data, index) => ({ index, data })), edges: edges.map((edge, index) => ({ ...edge, data: undefined, index })) });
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
            const stopped = entries.filter(({ reached }) => reached.has(index)).toSorted(Order.mapInput(Order.flip(Order.Number), Struct.get('instructions')))[0] ?? { name: functions[index]?.name ?? '', instructions: whole };
            const rows = heavy.length > 0 || inherited(blocks) || whole <= ceiling ? causes : [{ ...place, instructions: whole, rounds: 1 }];
            return rows.map((row) => ({ ...row, entry: { name: stopped.name, instructions: stopped.instructions } }));
        });
        const oversized = functions.flatMap(({ exported, place, returned, parameters }, index) => ((!exported || calledFunctions.has(index)) && (parameters > BY_VALUE_LIMIT || returned > BY_VALUE_LIMIT) ? [{ ...place, parameters, returned }] : []));
        return { recursive: components.filter(([first, ...rest]) => first !== undefined && (rest.length > 0 || Graph.hasEdge(graph, first, first))).flatMap(([first = 0]) => Array.fromNullishOr(functions[first]?.place)), excess, oversized };
    },
    counting: ['-S', '-passes=function(lowerswitch,fix-irreducible,instnamer,print<loops>,print<scalar-evolution>)', '-scalar-evolution-classify-expressions=0', '-o', '-', '-'],
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Air };
