import { Array, Cache, Cause, Context, Effect, Equal, Function, Layer, Number, Option, Predicate, RcRef, Record, Ref, Schedule, Stream } from 'effect';
import { type ProgramInfo, bindFramebufferInfo, createFramebufferInfo, createProgramInfoFromProgram, createTexture, setUniforms } from 'twgl.js';
import { ToneMap } from '#/programs/tone-map';

// --- [TYPES] ---------------------------------------------------------------------------

interface Pass {
    readonly fragment: string;
    readonly scale: number;
    readonly across: number;
    readonly steps: number | 'halving';
    readonly rate: number;
    readonly initial: readonly [number, number, number, number];
    readonly levels: boolean;
    readonly cells?: readonly [width: number, height: number];
}

interface Image {
    readonly texture: WebGLTexture;
    readonly version: number;
    readonly content?: unknown;
}

type Values = Record.ReadonlyRecord<string, unknown>;

type Params = Record.ReadonlyRecord<string, number | readonly number[]>;

interface Look {
    readonly params: Params;
    readonly values: Values;
    readonly settles: number;
}

interface Drawing extends Look {
    readonly finish: { readonly params: Params; readonly beat: number };
    readonly ramp: { readonly content: unknown; readonly paint: () => TexImageSource };
    readonly records: readonly (readonly number[])[];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const offsets = (steps: Pass['steps'], [width, height]: readonly [number, number]): readonly number[] => {
    const halvings = Math.ceil(Math.log2(Math.max(width, height)));
    return steps === 'halving' ? [0, ...Array.makeBy(halvings, (index) => 2 ** (halvings - 1 - index))] : Array.makeBy(steps, Function.identity);
};

const between = (from: Params, to: Params, share: number): Params =>
    Record.map(to, (end, name) => {
        const mixed = Array.zipWith(Array.ensure(from[name] ?? end), Array.ensure(end), (start, stop) => start + (stop - start) * share);
        return Predicate.isNumber(end) ? (mixed[0] ?? end) : mixed;
    });

const named = (group: string, values: Values): Values => Record.mapKeys(values, (name) => `${group}Values.${name}`);

const isImage = (value: unknown): value is Image => Predicate.hasProperty(value, 'texture');

const open = Effect.gen(function* () {
    const canvas = new OffscreenCanvas(1, 1);
    const gl = yield* Effect.acquireRelease(Effect.fromNullishOr(canvas.getContext('webgl2', { antialias: false, depth: false, powerPreference: 'low-power' })), (held) => Effect.sync(() => held.getExtension('WEBGL_lose_context')?.loseContext()));
    yield* Effect.fromNullishOr(gl.getExtension('EXT_color_buffer_half_float') ?? gl.getExtension('EXT_color_buffer_float'));
    const colorSpace: PredefinedColorSpace = matchMedia('(color-gamut: p3)').matches ? 'display-p3' : 'srgb';
    Object.assign(gl, { drawingBufferColorSpace: colorSpace, unpackColorSpace: colorSpace });

    const parallel = gl.getExtension('KHR_parallel_shader_compile');

    const linked = Effect.fnUntraced(function* (fragment: string) {
        const program = gl.createProgram();
        const shaders = [[gl.VERTEX_SHADER, ToneMap.vertex] as const, [gl.FRAGMENT_SHADER, fragment] as const].flatMap(([kind, source]) =>
            Array.fromNullishOr(gl.createShader(kind)).map((shader) => {
                gl.shaderSource(shader, source);
                gl.compileShader(shader);
                gl.attachShader(program, shader);
                return shader;
            }),
        );
        gl.linkProgram(program);
        const ended = Effect.sync(() => parallel === null || gl.isContextLost() || gl.getProgramParameter(program, parallel.COMPLETION_STATUS_KHR) === true);
        yield* ended.pipe(Effect.repeat({ until: Boolean, schedule: Schedule.exponential('1 millis') }));
        const isLinked = gl.getProgramParameter(program, gl.LINK_STATUS) === true;
        const refusal = Effect.sync(() => {
            const logs = [gl.getProgramInfoLog(program), ...shaders.map((shader) => gl.getShaderInfoLog(shader))];
            gl.deleteProgram(program);
            return new Cause.UnknownError(fragment, logs.filter(Predicate.isTruthy).join('\n'));
        });
        const refused = Effect.suspend(() => (gl.isContextLost() ? Effect.never : Effect.flip(refusal)));
        const info = yield* isLinked ? Effect.sync(() => createProgramInfoFromProgram(gl, program)) : refused;
        shaders.forEach((shader) => gl.deleteShader(shader));
        return info;
    });

    const programs = yield* Cache.make({ capacity: globalThis.Number.POSITIVE_INFINITY, lookup: (fragment: string) => Effect.tapError(linked(fragment), Effect.logError) });

    const image = (min: GLenum, mag: GLenum, wrapT: GLenum = gl.CLAMP_TO_EDGE) =>
        Effect.acquireRelease(
            Effect.sync((): Image => ({ texture: createTexture(gl, { width: 1, height: 1, min, mag, wrapS: gl.CLAMP_TO_EDGE, wrapT, auto: false }), version: 0 })),
            ({ texture }) => Effect.sync(() => gl.deleteTexture(texture)),
        );

    const put = (held: Image, content: unknown, write: () => void): Image => {
        gl.bindTexture(gl.TEXTURE_2D, held.texture);
        write();
        return { ...held, version: held.version + 1, content };
    };

    const filled = (held: Image, content: unknown, write: () => void): Image => (Equal.equals(held.content, content) ? held : put(held, content, write));

    const leveled = (texture: WebGLTexture) => {
        gl.bindTexture(gl.TEXTURE_2D, texture);
        gl.generateMipmap(gl.TEXTURE_2D);
    };

    const numbers = (held: Image, [internal, format, channels]: readonly [internal: GLenum, format: GLenum, channels: number], rows: readonly (readonly number[])[]) =>
        filled(held, rows, () => gl.texImage2D(gl.TEXTURE_2D, 0, internal, (rows[0]?.length ?? 0) / channels, rows.length, 0, format, gl.FLOAT, new Float32Array(rows.flat())));

    const pictured = (internal: GLenum, source: TexImageSource, flips: boolean) => {
        gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, flips);
        gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true);
        gl.texImage2D(gl.TEXTURE_2D, 0, internal, gl.RGBA, gl.UNSIGNED_BYTE, source);
        gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
        gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
    };

    const target = (initial: Pass['initial'], [width, height]: readonly [number, number]) =>
        Effect.acquireRelease(
            Effect.sync(() => {
                const texture = createTexture(gl, { internalFormat: gl.RGBA16F, width, height, min: gl.LINEAR_MIPMAP_LINEAR, mag: gl.LINEAR, wrap: gl.CLAMP_TO_EDGE, auto: false });
                const info = createFramebufferInfo(gl, [{ attachment: texture }], width, height);
                gl.clearBufferfv(gl.COLOR, 0, initial);
                leveled(texture);
                return { info, texture };
            }),
            ({ info, texture }) =>
                Effect.sync(() => {
                    gl.deleteFramebuffer(info.framebuffer);
                    gl.deleteTexture(texture);
                }),
        );

    const reads = ({ uniformSetters }: ProgramInfo, given: Values) => Record.filter(given, (_, name) => name in uniformSetters);

    const paint = (program: ProgramInfo, given: Values) => {
        gl.useProgram(program.program);
        setUniforms(
            program,
            Record.map(given, (value) => (isImage(value) ? value.texture : value)),
        );
        gl.drawArrays(gl.TRIANGLES, 0, 3);
    };

    const stage = Effect.fnUntraced(function* ({ initial, scale, across, steps, rate, levels, fragment, cells }: Pass, { width, height }: { readonly width: number; readonly height: number }) {
        const program = yield* Cache.get(programs, fragment);
        const share = across === 0 ? scale : Math.min(1, across / Math.min(width, height));
        const size = cells === undefined ? ([Math.max(1, Math.round(width * share)), Math.max(1, Math.round(height * share))] as const) : ([Math.ceil(width / cells[0]), Math.ceil(height / cells[1])] as const);
        const feeds = 'previousFrame' in program.uniformSetters;
        const last = yield* target(initial, size);
        const next = feeds ? yield* target(initial, size) : last;
        const seen: Values = {};
        const params: Params = {};
        return { program, size, rate, levels, steps: offsets(steps, size), evolves: feeds && steps !== 'halving', owed: 0, idle: 0, version: 0, seen, params, last, next };
    });

    type Stage = Effect.Success<ReturnType<typeof stage>>;

    const advance = (held: Stage, given: Values, wanted: Params, delta: number, settles: number) => {
        const { program, size, levels, steps, evolves } = held;
        const { 'frameValues.delta': _, ...own } = reads(program, given);
        const params = Record.filter(wanted, (_value, name) => `paramValues.${name}` in program.uniformSetters);
        const seen = Record.map(own, (value) => (isImage(value) ? value.version : value));
        const stirred = held.version === 0 || !Equal.equals([seen, params], [held.seen, held.params]);
        const idle = stirred ? 0 : held.idle + delta;
        const owed = held.owed + delta;
        const [each, times] = Option.match(Number.divide(1, held.rate), { onNone: () => [delta, 1] as const, onSome: (step) => [step, held.version === 0 ? 1 : Math.floor(owed / step)] as const });
        const works = times > 0 && (stirred || (evolves && delta > 0 && idle < settles));
        const rounds = Array.makeBy(works ? times : 0, (round) => ({ ...own, ...named('before', between(held.params, params, round / times)), ...named('param', between(held.params, params, (round + 1) / times)) }));
        const { last, next } = rounds
            .flatMap((values) => steps.map((step) => ({ ...values, 'frameValues.step': step })))
            .reduce<Pick<Stage, 'last' | 'next'>>((pair, values) => {
                bindFramebufferInfo(gl, pair.next.info);
                paint(program, { ...values, 'frameValues.extent': size, 'frameValues.delta': each, previousFrame: pair.last.texture });
                return { last: pair.next, next: pair.last };
            }, held);
        Array.fromNullishOr(works && levels ? last.texture : null).forEach(leveled);
        return { works: works || (evolves && idle < settles), stage: { ...held, idle, last, next, owed: Number.clamp(owed - (works ? times * each : 0), { minimum: 0, maximum: each }), version: held.version + globalThis.Number(works), ...(works && { seen, params }) } };
    };

    const run = (stages: readonly Stage[], given: Values, { params, values, settles }: Look, delta: number) =>
        Array.mapAccum(stages, { given: { ...given, ...values }, works: false }, (before, held, index) => {
            const { works, stage: after } = advance(held, before.given, params, delta, settles);
            const drawn: Image = { texture: after.last.texture, version: after.version };
            return [{ given: { ...before.given, [`passFrame${index}`]: drawn, drawingFrame: drawn }, works: works || before.works }, after];
        });

    const fitted = ({ width, height }: { readonly width: number; readonly height: number }) => {
        Object.assign(canvas, { width: Math.max(canvas.width, width), height: Math.max(canvas.height, height) });
        Object.assign(canvas, { width: gl.drawingBufferWidth, height: gl.drawingBufferHeight });
        const share = Math.min(1, canvas.width / width, canvas.height / height);
        return { width: Math.max(1, Math.floor(width * share)), height: Math.max(1, Math.floor(height * share)) };
    };

    const shown = (painter: CanvasRenderingContext2D, { width, height }: ReturnType<typeof fitted>, program: ProgramInfo, given: Values): WebGLSync | null => {
        const { canvas: into } = painter;
        Object.assign(into, (into.width !== width || into.height !== height) && { width, height });
        gl.bindFramebuffer(gl.FRAMEBUFFER, null);
        gl.viewport(0, 0, width, height);
        paint(program, { ...given, 'frameValues.extent': [width, height] });
        Object.assign(painter, { globalCompositeOperation: 'copy' }).drawImage(canvas, 0, canvas.height - height, width, height, 0, 0, width, height);
        return gl.fenceSync(gl.SYNC_GPU_COMMANDS_COMPLETE, 0);
    };

    return {
        colorSpace,
        lost: Stream.runHead(Stream.fromEventListener(canvas, 'webglcontextlost')),
        surface: Effect.fnUntraced(function* ({ influence, layers, ...box }: { readonly influence: readonly Pass[]; readonly layers: readonly (readonly Pass[])[]; readonly width: number; readonly height: number }) {
            const size = fitted(box);
            const [closing] = ToneMap.passes;
            const finish = yield* Cache.get(programs, closing.fragment);
            const calm = yield* target([0, 0, 0, 0], [1, 1]);
            const opened = yield* Effect.all({
                pictures: Effect.replicateEffect(image(gl.LINEAR_MIPMAP_LINEAR, gl.LINEAR), 4),
                presses: image(gl.NEAREST, gl.NEAREST),
                influence: Effect.forEach(influence, (pass) => stage(pass, size)),
                layers: Effect.forEach(layers, (passes) => Effect.all({ stages: Effect.forEach(passes, (pass) => stage(pass, size), { concurrency: 'unbounded' }), closing: stage(closing, size), ramp: image(gl.LINEAR, gl.LINEAR, gl.MIRRORED_REPEAT), records: image(gl.NEAREST, gl.NEAREST) }), {
                    concurrency: 'unbounded',
                }),
            });
            const state = yield* Ref.make<typeof opened & { readonly seen: Values; readonly fence: WebGLSync | null }>({ ...opened, seen: {}, fence: null });
            return {
                reads: (index: number) => opened.layers.some(({ stages }) => stages.some(({ program: { uniformSetters } }) => `picture${index}Frame` in uniformSetters || (index === 0 && 'sourceFrame' in uniformSetters))),
                picture: (source: TexImageSource, index: number) =>
                    Ref.get(state).pipe(
                        Effect.flatMap(({ pictures }) =>
                            Effect.try({
                                try: () =>
                                    pictures.map((slot, at) =>
                                        at === index
                                            ? put(slot, source, () => {
                                                  pictured(gl.SRGB8_ALPHA8, source, true);
                                                  gl.generateMipmap(gl.TEXTURE_2D);
                                              })
                                            : slot,
                                    ),
                                catch: (error) => new Cause.UnknownError(error),
                            }),
                        ),
                        Effect.flatMap((pictures) => Ref.update(state, (held) => ({ ...held, pictures }))),
                        Effect.tapError(Effect.logError),
                    ),
                draw: Effect.fnUntraced(function* (
                    painter: CanvasRenderingContext2D,
                    delta: number,
                    { frame, places, presses, influence: stirring, layers: looks }: { readonly frame: Values; readonly places: readonly (readonly number[])[]; readonly presses: readonly (readonly number[])[]; readonly influence: Look; readonly layers: readonly Drawing[] },
                ) {
                    const held = yield* Ref.get(state);
                    const pressRows = numbers(held.presses, [gl.RGBA32F, gl.RGBA, 4], presses);
                    const shared: Values = { ...frame, pressRows, ...Record.fromEntries(held.pictures.flatMap((picture, index) => [[`picture${index}Frame`, picture] as const, [`picture${index}Place`, places[index] ?? [0, 0, 1, 1]] as const])) };
                    const [stirred, influenced] = run(held.influence, shared, stirring, delta);
                    const settled: Values = { ...shared, influenceFrame: stirred.given['drawingFrame'] ?? { texture: calm.texture, version: 0 } };
                    const first: { readonly works: boolean; readonly source: Values; readonly given: Values } = { works: stirred.works, source: { sourceFrame: held.pictures[0], sourcePlace: places[0] ?? [0, 0, 1, 1] }, given: settled };
                    const [ended, drawn] = Array.mapAccum(Array.zip(held.layers, looks), first, (before, [layer, look], index) => {
                        const rampRows = filled(layer.ramp, look.ramp.content, () => pictured(gl.RGBA, look.ramp.paint(), false));
                        const recordRows = numbers(layer.records, [gl.RG32F, gl.RG, 2], look.records);
                        const [after, stages] = run(layer.stages, { ...settled, ...before.source, rampRows, recordRows }, look, delta);
                        const given = { ...after.given, 'frameValues.beat': look.finish.beat };
                        const { works, stage: closed } = index === looks.length - 1 ? { works: false, stage: layer.closing } : advance(layer.closing, given, look.finish.params, delta, 0);
                        const source = { sourceFrame: { texture: closed.last.texture, version: closed.version }, sourcePlace: [0, 0, 1, 1] };
                        return [
                            { works: before.works || after.works || works, source, given: { ...given, ...named('param', look.finish.params) } },
                            { stages, closing: closed, ramp: rampRows, records: recordRows },
                        ];
                    });
                    const own = reads(finish, ended.given);
                    const seen = Record.map(own, (value) => (isImage(value) ? value.version : value));
                    const fresh = !Equal.equals(seen, held.seen);
                    const behind = held.fence !== null && gl.getSyncParameter(held.fence, gl.SYNC_STATUS) === gl.UNSIGNALED;
                    gl.deleteSync(fresh ? held.fence : null);
                    yield* Ref.set(state, { ...held, presses: pressRows, influence: influenced, layers: drawn, seen, fence: fresh ? shown(painter, size, finish, own) : held.fence });
                    return { works: fresh || ended.works, behind };
                }),
            };
        }),
    };
});

class RenderingContext extends Context.Service<RenderingContext>()('@rasm/web-effects/rendering-context/RenderingContext', {
    make: Effect.gen(function* () {
        const shared: RcRef.RcRef<Effect.Success<typeof open>, Effect.Error<typeof open>> = yield* RcRef.make({
            acquire: Effect.tap(open, ({ lost }) =>
                Effect.forkScoped(
                    Effect.andThen(
                        lost,
                        Effect.suspend(() => RcRef.invalidate(shared)),
                    ),
                    { startImmediately: true },
                ),
            ),
            idleTimeToLive: '2 seconds',
        });
        return shared;
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RenderingContext };
