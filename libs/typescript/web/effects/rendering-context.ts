import { Array, Cache, Cause, Context, Effect, Equal, Function, Layer, MutableRef, Predicate, RcRef, Record, Schedule, Stream } from 'effect';
import { type ProgramInfo, bindFramebufferInfo, createFramebufferInfo, createProgramInfoFromProgram, createTexture, setUniforms } from 'twgl.js';
import { ToneMap } from '#/programs/tone-map';

// --- [VALUES] --------------------------------------------------------------------------

const CLOSING = { fragment: ToneMap.fragment, scale: 1, across: 0, steps: 1, rate: 0, initial: [0, 0, 0, 0], hasMipmaps: false } as const;

const WHOLE = [0, 0, 1, 1] as const;

// --- [TYPES] ---------------------------------------------------------------------------

interface Pass {
    readonly fragment: string;
    readonly scale: number;
    readonly across: number;
    readonly steps: number | 'halving';
    readonly rate: number;
    readonly initial: readonly [number, number, number, number];
    readonly hasMipmaps: boolean;
    readonly cells?: readonly [width: number, height: number];
}

interface Image {
    readonly texture: WebGLTexture;
    readonly version: number;
}

type Values = Record.ReadonlyRecord<string, unknown>;

type Params = Record.ReadonlyRecord<string, number | readonly number[]>;

interface Look {
    readonly params: Params;
    readonly values: Values;
    readonly settles: number;
}

interface Drawing extends Look {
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

const versions = (values: Values): Values => Record.map(values, (value) => (isImage(value) ? value.version : value));

const reads = ({ uniformSetters }: ProgramInfo, given: Values): Values => Record.filter(given, (_, name) => name in uniformSetters);

const open = Effect.gen(function* () {
    const canvas = new OffscreenCanvas(1, 1);
    const gl = yield* Effect.acquireRelease(Effect.fromNullishOr(canvas.getContext('webgl2', { antialias: false, depth: false, powerPreference: 'low-power' })), (context) => Effect.sync(() => context.getExtension('WEBGL_lose_context')?.loseContext()));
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

    const programs = yield* Cache.make({ capacity: Number.POSITIVE_INFINITY, lookup: (fragment: string) => Effect.tapError(linked(fragment), Effect.logError) });

    const image = Effect.fnUntraced(function* (min: GLenum, mag: GLenum, wrapT: GLenum = gl.CLAMP_TO_EDGE) {
        const texture = yield* Effect.acquireRelease(
            Effect.sync(() => createTexture(gl, { width: 1, height: 1, min, mag, wrapS: gl.CLAMP_TO_EDGE, wrapT, auto: false })),
            (held) => Effect.sync(() => gl.deleteTexture(held)),
        );
        const held = MutableRef.make<Image & { readonly content?: unknown }>({ texture, version: 0 });
        const put = (upload: () => void, content?: unknown): Image => {
            gl.bindTexture(gl.TEXTURE_2D, texture);
            upload();
            return MutableRef.updateAndGet(held, ({ version }) => ({ texture, version: version + 1, content }));
        };
        return { get: () => MutableRef.get(held), put, fill: (content: unknown, upload: () => void): Image => (Equal.equals(MutableRef.get(held).content, content) ? MutableRef.get(held) : put(upload, content)) };
    });

    const unpacks = (flips: boolean, premultiplies: boolean) => {
        gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, flips);
        gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, premultiplies);
    };

    const pixels = (internal: GLenum, source: TexImageSource, flips: boolean) => {
        unpacks(flips, true);
        gl.texImage2D(gl.TEXTURE_2D, 0, internal, gl.RGBA, gl.UNSIGNED_BYTE, source);
    };

    const numbers = ([internal, format, channels]: readonly [internal: GLenum, format: GLenum, channels: number], rows: readonly (readonly number[])[]) => {
        unpacks(false, false);
        gl.texImage2D(gl.TEXTURE_2D, 0, internal, (rows[0]?.length ?? 0) / channels, rows.length, 0, format, gl.FLOAT, new Float32Array(rows.flat()));
    };

    const leveled = (texture: WebGLTexture) => {
        gl.bindTexture(gl.TEXTURE_2D, texture);
        gl.generateMipmap(gl.TEXTURE_2D);
    };

    const target = ({ initial, hasMipmaps }: Pick<Pass, 'initial' | 'hasMipmaps'>, [width, height]: readonly [number, number]) =>
        Effect.acquireRelease(
            Effect.sync(() => {
                const texture = createTexture(gl, { internalFormat: gl.RGBA16F, width, height, min: hasMipmaps ? gl.LINEAR_MIPMAP_LINEAR : gl.LINEAR, mag: gl.LINEAR, wrap: gl.CLAMP_TO_EDGE, auto: false });
                const info = createFramebufferInfo(gl, [{ attachment: texture }], width, height);
                gl.clearBufferfv(gl.COLOR, 0, initial);
                return { info, texture };
            }),
            ({ info, texture }) =>
                Effect.sync(() => {
                    gl.deleteFramebuffer(info.framebuffer);
                    gl.deleteTexture(texture);
                }),
        );

    const paint = (program: ProgramInfo, given: Values) => {
        gl.useProgram(program.program);
        setUniforms(
            program,
            Record.map(given, (value) => (isImage(value) ? value.texture : value)),
        );
        gl.drawArrays(gl.TRIANGLES, 0, 3);
    };

    const stage = Effect.fnUntraced(function* (pass: Pass, { width, height }: { readonly width: number; readonly height: number }) {
        const { scale, across, steps, rate, hasMipmaps, fragment, cells } = pass;
        const program = yield* Cache.get(programs, fragment);
        const share = across === 0 ? scale : Math.min(1, across / Math.min(width, height));
        const size = cells === undefined ? ([Math.max(1, Math.round(width * share)), Math.max(1, Math.round(height * share))] as const) : ([Math.ceil(width / cells[0]), Math.ceil(height / cells[1])] as const);
        const feeds = 'previousFrame' in program.uniformSetters;
        const hasFeedback = feeds && steps !== 'halving';
        const spread = offsets(steps, size);
        const last = yield* target(pass, size);
        const next = feeds ? yield* target(pass, size) : last;
        const fresh: { readonly seen: Values; readonly params: Params } = { seen: {}, params: {} };
        const held = MutableRef.make({ ...fresh, last, next, version: 0, owed: 0, idle: 0 });
        return (given: Values, { params: wanted, settles }: Look, delta: number) => {
            const before = MutableRef.get(held);
            const { 'frameValues.delta': _, ...own } = reads(program, given);
            const params = Record.filter(wanted, (_value, name) => `paramValues.${name}` in program.uniformSetters);
            const seen = versions(own);
            const stirred = before.version === 0 || !Equal.equals([seen, params], [before.seen, before.params]);
            const idle = stirred ? 0 : before.idle + delta;
            const owed = before.owed + delta;
            const each = rate > 0 ? 1 / rate : delta;
            const times = rate > 0 && before.version > 0 ? Math.floor(owed / each) : 1;
            const works = times > 0 && (stirred || (hasFeedback && delta > 0 && idle < settles));
            const rounds = works ? Array.makeBy(times, (round) => ({ ...own, ...named('before', between(before.params, params, round / times)), ...named('param', between(before.params, params, (round + 1) / times)) })) : [];
            const pair = rounds
                .flatMap((values) => spread.map((step) => ({ ...values, 'frameValues.step': step })))
                .reduce<Pick<typeof before, 'last' | 'next'>>((targets, values) => {
                    bindFramebufferInfo(gl, targets.next.info);
                    paint(program, { ...values, 'frameValues.extent': size, 'frameValues.delta': each, previousFrame: targets.last.texture });
                    return { last: targets.next, next: targets.last };
                }, before);
            Array.fromNullishOr(works && hasMipmaps ? pair.last.texture : null).forEach(leveled);
            const version = before.version + Number(works);
            MutableRef.set(held, { ...before, ...(works && { seen, params }), last: pair.last, next: pair.next, version, idle, owed: works ? Math.max(owed - times * each, 0) : Math.min(owed, each) });
            return { works: stirred || (hasFeedback && idle < settles), image: { texture: pair.last.texture, version } };
        };
    });

    const run = (stages: readonly Effect.Success<ReturnType<typeof stage>>[], given: Values, look: Look, delta: number) =>
        stages.reduce<{ readonly given: Values; readonly works: boolean }>(
            (before, draw, index) => {
                const { works, image: drawingFrame } = draw(before.given, look, delta);
                return { given: { ...before.given, [`passFrame${index}`]: drawingFrame, drawingFrame }, works: works || before.works };
            },
            { given: { ...given, ...look.values }, works: false },
        );

    const fitted = ({ width, height }: { readonly width: number; readonly height: number }) => {
        Object.assign(canvas, { width: Math.max(canvas.width, width), height: Math.max(canvas.height, height) });
        Object.assign(canvas, { width: gl.drawingBufferWidth, height: gl.drawingBufferHeight });
        const share = Math.min(1, canvas.width / width, canvas.height / height);
        return { width: Math.max(1, Math.floor(width * share)), height: Math.max(1, Math.floor(height * share)) };
    };

    const shown = (painter: CanvasRenderingContext2D, { width, height }: ReturnType<typeof fitted>, program: ProgramInfo, given: Values): WebGLSync | null => {
        const { canvas: visibleCanvas } = painter;
        Object.assign(visibleCanvas, (visibleCanvas.width !== width || visibleCanvas.height !== height) && { width, height });
        gl.bindFramebuffer(gl.FRAMEBUFFER, null);
        gl.viewport(0, 0, width, height);
        paint(program, { ...given, 'frameValues.extent': [width, height] });
        Object.assign(painter, { globalCompositeOperation: 'copy' }).drawImage(canvas, 0, canvas.height - height, width, height, 0, 0, width, height);
        const fence = gl.fenceSync(gl.SYNC_GPU_COMMANDS_COMPLETE, 0);
        gl.flush();
        return fence;
    };

    return {
        colorSpace,
        lost: Stream.runHead(Stream.fromEventListener(canvas, 'webglcontextlost')),
        surface: Effect.fnUntraced(function* ({ influence, layers, ...box }: { readonly influence: readonly Pass[]; readonly layers: readonly (readonly Pass[])[]; readonly width: number; readonly height: number }) {
            const size = fitted(box);
            const finish = yield* Cache.get(programs, CLOSING.fragment);
            const calm = yield* image(gl.NEAREST, gl.NEAREST);
            const pressed = yield* image(gl.NEAREST, gl.NEAREST);
            const pictures = yield* Effect.replicateEffect(image(gl.LINEAR_MIPMAP_LINEAR, gl.LINEAR), 4);
            const stirs = yield* Effect.forEach(influence, (pass) => stage(pass, size));
            const drawings = yield* Effect.forEach(
                layers,
                (passes, index) => Effect.all({ stages: Effect.forEach(index < layers.length - 1 ? [...passes, CLOSING] : passes, (pass) => stage(pass, size), { concurrency: 'unbounded' }), ramp: image(gl.LINEAR, gl.LINEAR, gl.MIRRORED_REPEAT), records: image(gl.NEAREST, gl.NEAREST) }),
                { concurrency: 'unbounded' },
            );
            const linkedPrograms = yield* Effect.forEach(layers.flat(), ({ fragment }) => Cache.get(programs, fragment));
            const held = MutableRef.make<{ readonly seen: Values; readonly fence: WebGLSync | null }>({ seen: {}, fence: null });
            return {
                reads: pictures.flatMap((_, index) => (linkedPrograms.some(({ uniformSetters }) => `picture${index}Frame` in uniformSetters || (index === 0 && 'sourceFrame' in uniformSetters)) ? [index] : [])),
                picture: (source: TexImageSource, index: number) =>
                    Effect.try({
                        try: () =>
                            pictures[index]?.put(() => {
                                pixels(gl.SRGB8_ALPHA8, source, true);
                                gl.generateMipmap(gl.TEXTURE_2D);
                            }),
                        catch: (error) => new Cause.UnknownError(error),
                    }).pipe(Effect.tapError(Effect.logError), Effect.isSuccess),
                draw: (
                    painter: CanvasRenderingContext2D,
                    delta: number,
                    { frame, places, presses, influence: stirring, layers: looks }: { readonly frame: Values; readonly places: readonly (readonly number[])[]; readonly presses: readonly (readonly number[])[]; readonly influence: Look; readonly layers: readonly Drawing[] },
                ) => {
                    const placed = pictures.flatMap((picture, index) => [[`picture${index}Frame`, picture.get()] as const, [`picture${index}Place`, places[index] ?? WHOLE] as const]);
                    const shared: Values = { ...frame, ...Record.fromEntries(placed), pressRows: pressed.fill(presses, () => numbers([gl.RGBA32F, gl.RGBA, 4], presses)) };
                    const stirred = run(stirs, shared, stirring, delta);
                    const settled: Values = { ...shared, influenceFrame: stirred.given['drawingFrame'] ?? calm.get() };
                    const ended = Array.zip(drawings, looks).reduce<{ readonly works: boolean; readonly source: Values; readonly given: Values }>(
                        (before, [{ stages, ramp, records }, look], index) => {
                            const rampRows = ramp.fill(look.ramp.content, () => pixels(gl.RGBA, look.ramp.paint(), false));
                            const recordRows = records.fill(look.records, () => numbers([gl.RG32F, gl.RG, 2], look.records));
                            const { given, works } = run(stages, { ...settled, ...before.source, rampRows, recordRows, 'layerValues.over': Number(index > 0), 'layerValues.beneath': Number(index < looks.length - 1) }, look, delta);
                            return { works: before.works || works, source: { sourceFrame: given['drawingFrame'], sourcePlace: WHOLE }, given };
                        },
                        { works: stirred.works, source: { sourceFrame: pictures[0]?.get(), sourcePlace: places[0] ?? WHOLE }, given: settled },
                    );
                    const { seen: before, fence } = MutableRef.get(held);
                    const own = reads(finish, ended.given);
                    const seen = versions(own);
                    const fresh = !Equal.equals(seen, before);
                    const behind = fence !== null && gl.getSyncParameter(fence, gl.SYNC_STATUS) === gl.UNSIGNALED;
                    gl.deleteSync(fresh ? fence : null);
                    MutableRef.set(held, { seen, fence: fresh ? shown(painter, size, finish, own) : fence });
                    return { works: fresh || ended.works, behind };
                },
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
