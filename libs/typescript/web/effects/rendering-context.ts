import { Array, Cache, Cause, Context, Effect, Equal, Function, Layer, MutableRef, Number, Predicate, RcRef, Record, Schedule, Stream } from 'effect';
import { type ProgramInfo, bindFramebufferInfo, createFramebufferInfo, createProgramInfoFromProgram, createTexture, setUniforms } from 'twgl.js';
import { ToneMap } from '#/generated/tone-map';
import { Pass } from '#/shaders/pass.gpu';

// --- [VALUES] --------------------------------------------------------------------------

const CLOSING = Pass.make({ fragment: ToneMap.fragment });
const WHOLE = [0, 0, 1, 1] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Params = Record.ReadonlyRecord<string, number | readonly number[]>;
type RenderPass = typeof Pass.Type & { readonly cells?: readonly [width: number, height: number] };
type Values = Record.ReadonlyRecord<string, unknown>;

interface Image {
    readonly texture: WebGLTexture;
    readonly version: number;
}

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

const interpolateParams = (from: Params, to: Params, share: number): Params =>
    Record.map(to, (end, name) => {
        const mixed = Array.zipWith(Array.ensure(from[name] ?? end), Array.ensure(end), (start, stop) => start + (stop - start) * share);
        return Predicate.isNumber(end) ? (mixed[0] ?? end) : mixed;
    });

const offsets = (steps: RenderPass['steps'], [width, height]: readonly [number, number]): readonly number[] => {
    const halvings = Math.ceil(Math.log2(Math.max(width, height)));
    return steps === 'halving' ? [0, ...globalThis.Array.from({ length: halvings }, (_, index) => 2 ** (halvings - 1 - index))] : Array.makeBy(steps, Function.identity);
};

const isImage = (value: unknown): value is Image => Predicate.hasProperty(value, 'texture');
const prefixNames = (group: string, values: Values): Values => Record.mapKeys(values, (name) => `${group}Values.${name}`);
const selectUniforms = ({ uniformSetters }: ProgramInfo, uniforms: Values): Values => Record.filter(uniforms, (_, name) => name in uniformSetters);
const versions = (values: Values): Values => Record.map(values, (value) => (isImage(value) ? value.version : value));

const open = Effect.gen(function* () {
    const canvas = new OffscreenCanvas(1, 1);
    const gl = yield* Effect.acquireRelease(Effect.fromNullishOr(canvas.getContext('webgl2', { antialias: false, depth: false, powerPreference: 'low-power' })), (context) => Effect.sync(() => context.getExtension('WEBGL_lose_context')?.loseContext()));
    yield* Effect.fromNullishOr(gl.getExtension('EXT_color_buffer_half_float') ?? gl.getExtension('EXT_color_buffer_float'));
    const supportsP3 = 'drawingBufferColorSpace' in gl && 'unpackColorSpace' in gl && matchMedia('(color-gamut: p3)').matches;
    const colorSpace: PredefinedColorSpace = supportsP3 ? 'display-p3' : 'srgb';
    Object.assign(gl, supportsP3 && { drawingBufferColorSpace: colorSpace, unpackColorSpace: colorSpace });
    const parallel = gl.getExtension('KHR_parallel_shader_compile');

    const linkProgram = Effect.fnUntraced(function* (fragment: string) {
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
        const completion = Effect.sync(() => parallel === null || gl.isContextLost() || gl.getProgramParameter(program, parallel.COMPLETION_STATUS_KHR) === true);
        const refusal = Effect.sync(() => {
            const logs = [gl.getProgramInfoLog(program), ...shaders.map((shader) => gl.getShaderInfoLog(shader))];
            return new Cause.UnknownError(fragment, logs.filter(Predicate.isTruthy).join('\n'));
        });
        const refused = Effect.suspend(() => (gl.isContextLost() ? Effect.never : Effect.flip(refusal)));
        return yield* completion.pipe(
            Effect.repeat({ until: Boolean, schedule: Schedule.exponential('1 millis') }),
            Effect.andThen(() => (gl.getProgramParameter(program, gl.LINK_STATUS) === true ? Effect.succeed(createProgramInfoFromProgram(gl, program)) : refused)),
            Effect.ensuring(Effect.sync(() => shaders.forEach((shader) => gl.deleteShader(shader)))),
            Effect.onError(() => Effect.sync(() => gl.deleteProgram(program))),
        );
    });

    const programs = yield* Cache.make({ capacity: globalThis.Number.POSITIVE_INFINITY, lookup: (fragment: string) => Effect.tapError(linkProgram(fragment), Effect.logError) });

    const image = Effect.fnUntraced(function* (min: GLenum, mag: GLenum, wrapT: GLenum = gl.CLAMP_TO_EDGE) {
        const texture = yield* Effect.acquireRelease(
            Effect.sync(() => createTexture(gl, { width: 1, height: 1, min, mag, wrapS: gl.CLAMP_TO_EDGE, wrapT, auto: false })),
            (handle) => Effect.sync(() => gl.deleteTexture(handle)),
        );
        const imageState = MutableRef.make<Image & { readonly content?: unknown }>({ texture, version: 0 });
        const put = (upload: () => void, content?: unknown): Image => {
            gl.bindTexture(gl.TEXTURE_2D, texture);
            upload();
            return MutableRef.updateAndGet(imageState, ({ version }) => ({ texture, version: version + 1, content }));
        };
        return { get: () => MutableRef.get(imageState), put, fill: (content: unknown, upload: () => void): Image => (Equal.equals(MutableRef.get(imageState).content, content) ? MutableRef.get(imageState) : put(upload, content)) };
    });

    const setUnpackState = (flips: boolean, premultiplies: boolean) => {
        gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, flips);
        gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, premultiplies);
    };

    const uploadPixels = (internal: GLenum, source: TexImageSource, flips: boolean) => {
        setUnpackState(flips, true);
        gl.texImage2D(gl.TEXTURE_2D, 0, internal, gl.RGBA, gl.UNSIGNED_BYTE, source);
    };

    const uploadNumbers = ([internal, format, channels]: readonly [internal: GLenum, format: GLenum, channels: number], rows: readonly (readonly number[])[]) => {
        setUnpackState(false, false);
        gl.texImage2D(gl.TEXTURE_2D, 0, internal, (rows[0]?.length ?? 0) / channels, rows.length, 0, format, gl.FLOAT, new Float32Array(rows.flat()));
    };

    const updateMipmaps = (texture: WebGLTexture) => {
        gl.bindTexture(gl.TEXTURE_2D, texture);
        gl.generateMipmap(gl.TEXTURE_2D);
    };

    const target = ({ initial, hasMipmaps }: Pick<RenderPass, 'initial' | 'hasMipmaps'>, [width, height]: readonly [number, number]) =>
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

    const paint = (program: ProgramInfo, uniforms: Values) => {
        gl.useProgram(program.program);
        setUniforms(
            program,
            Record.map(uniforms, (value) => (isImage(value) ? value.texture : value)),
        );
        gl.drawArrays(gl.TRIANGLES, 0, 3);
    };

    const stage = Effect.fnUntraced(function* (pass: RenderPass, { width, height }: { readonly width: number; readonly height: number }) {
        const { scale, resolution, steps, rate, hasMipmaps, fragment, cells } = pass;
        const program = yield* Cache.get(programs, fragment);
        const share = resolution === 0 ? scale : Math.min(1, resolution / Math.min(width, height));
        const size = cells === undefined ? ([Math.max(1, Math.round(width * share)), Math.max(1, Math.round(height * share))] as const) : ([Math.ceil(width / cells[0]), Math.ceil(height / cells[1])] as const);
        const feeds = 'previousFrame' in program.uniformSetters;
        const hasFeedback = feeds && steps !== 'halving';
        const spread = offsets(steps, size);
        const last = yield* target(pass, size);
        const next = feeds ? yield* target(pass, size) : last;
        const fresh: { readonly uniformVersions: Values; readonly params: Params } = { uniformVersions: {}, params: {} };
        const stageState = MutableRef.make({ ...fresh, last, next, version: 0, owed: 0, idle: 0 });
        const draw = (uniforms: Values, { params: targetParams, settles }: Look, delta: number) => {
            const before = MutableRef.get(stageState);
            const { 'frameValues.delta': _, ...own } = selectUniforms(program, uniforms);
            const params = Record.filter(targetParams, (_value, name) => `paramValues.${name}` in program.uniformSetters || `beforeValues.${name}` in program.uniformSetters);
            const uniformVersions = versions(own);
            const hasChanged = before.version === 0 || !Equal.equals([uniformVersions, params], [before.uniformVersions, before.params]);
            const idle = hasChanged ? 0 : before.idle + delta;
            const owed = before.owed + delta;
            const each = rate > 0 ? 1 / rate : delta;
            const times = rate > 0 && before.version > 0 ? Math.floor(owed / each) : 1;
            const works = times > 0 && (hasChanged || (hasFeedback && delta > 0 && idle < settles));
            const rounds = works ? Array.makeBy(times, (round) => ({ ...own, ...prefixNames('before', interpolateParams(before.params, params, round / times)), ...prefixNames('param', interpolateParams(before.params, params, (round + 1) / times)) })) : [];
            const pair = rounds
                .flatMap((values) => spread.map((step) => ({ ...values, 'frameValues.step': step })))
                .reduce<Pick<typeof before, 'last' | 'next'>>((targets, values) => {
                    bindFramebufferInfo(gl, targets.next.info);
                    paint(program, { ...values, 'frameValues.extent': size, 'frameValues.delta': each, previousFrame: targets.last.texture });
                    return { last: targets.next, next: targets.last };
                }, before);
            Array.fromNullishOr(works && hasMipmaps ? pair.last.texture : null).forEach(updateMipmaps);
            const version = before.version + globalThis.Number(works);
            MutableRef.set(stageState, { ...before, ...(works && { uniformVersions, params }), last: pair.last, next: pair.next, version, idle, owed: works ? Math.max(owed - times * each, 0) : Math.min(owed, each) });
            return { works: hasChanged || (hasFeedback && idle < settles), image: { texture: pair.last.texture, version } };
        };
        return { draw, inputs: pass === CLOSING ? {} : program.uniformSetters };
    });

    const run = (stages: readonly Effect.Success<ReturnType<typeof stage>>[], uniforms: Values, look: Look, delta: number) =>
        stages.reduce<{ readonly uniforms: Values; readonly works: boolean }>(
            (before, { draw }, index) => {
                const { works, image: drawingFrame } = draw(before.uniforms, look, delta);
                return { uniforms: { ...before.uniforms, [`passFrame${index}`]: drawingFrame, drawingFrame }, works: works || before.works };
            },
            { uniforms: { ...uniforms, ...look.values }, works: false },
        );

    const fitCanvas = ({ width, height }: { readonly width: number; readonly height: number }) => {
        Object.assign(canvas, { width: Math.max(canvas.width, width), height: Math.max(canvas.height, height) });
        Object.assign(canvas, { width: gl.drawingBufferWidth, height: gl.drawingBufferHeight });
        const share = Math.min(1, canvas.width / width, canvas.height / height);
        return { width: Math.max(1, Math.floor(width * share)), height: Math.max(1, Math.floor(height * share)) };
    };

    const present = (painter: CanvasRenderingContext2D, { width, height }: ReturnType<typeof fitCanvas>, program: ProgramInfo, uniforms: Values): WebGLSync | null => {
        const { canvas: visibleCanvas } = painter;
        Object.assign(visibleCanvas, (visibleCanvas.width !== width || visibleCanvas.height !== height) && { width, height });
        gl.bindFramebuffer(gl.FRAMEBUFFER, null);
        gl.viewport(0, 0, width, height);
        paint(program, { ...uniforms, 'frameValues.extent': [width, height] });
        Object.assign(painter, { globalCompositeOperation: 'copy' }).drawImage(canvas, 0, canvas.height - height, width, height, 0, 0, width, height);
        const fence = gl.fenceSync(gl.SYNC_GPU_COMMANDS_COMPLETE, 0);
        gl.flush();
        return fence;
    };

    return {
        colorSpace,
        lost: Stream.runHead(Stream.fromEventListener(canvas, 'webglcontextlost')),
        surface: Effect.fnUntraced(function* ({ influence, layers, ...box }: { readonly influence: readonly RenderPass[]; readonly layers: readonly (readonly RenderPass[])[]; readonly width: number; readonly height: number }) {
            const size = fitCanvas(box);
            const finish = yield* Cache.get(programs, CLOSING.fragment);
            const calmImage = yield* image(gl.NEAREST, gl.NEAREST);
            const pressImage = yield* image(gl.NEAREST, gl.NEAREST);
            const stirs = yield* Effect.forEach(influence, (pass) => stage(pass, size));
            const drawings = yield* Effect.forEach(
                layers,
                (passes, index) => Effect.all({ stages: Effect.forEach(index < layers.length - 1 ? [...passes, CLOSING] : passes, (pass) => stage(pass, size), { concurrency: 'unbounded' }), ramp: image(gl.LINEAR, gl.LINEAR, gl.MIRRORED_REPEAT), records: image(gl.NEAREST, gl.NEAREST) }),
                { concurrency: 'unbounded' },
            );
            const pictureSlots = Array.dedupe(
                drawings.flatMap(({ stages }, layer) =>
                    stages.flatMap(({ inputs }) =>
                        Object.keys(inputs).flatMap((name) => {
                            const slot = /^picture(?<slot>\d+)Frame$/v.exec(name)?.groups?.['slot'];
                            return layer === 0 && name === 'sourceFrame' ? [0] : Array.fromNullishOr(slot).map(globalThis.Number);
                        }),
                    ),
                ),
            ).toSorted(Number.Order);
            const pictures = new Map(yield* Effect.forEach(pictureSlots, (slot) => Effect.map(image(gl.LINEAR_MIPMAP_LINEAR, gl.LINEAR), (texture) => [slot, texture] as const)));
            const surfaceState = MutableRef.make<{ readonly uniformVersions: Values; readonly fence: WebGLSync | null }>({ uniformVersions: {}, fence: null });
            yield* Effect.addFinalizer(() => Effect.sync(() => gl.deleteSync(MutableRef.get(surfaceState).fence)));
            return {
                pictureSlots,
                picture: (source: TexImageSource, index: number) =>
                    Effect.try({
                        try: () =>
                            pictures.get(index)?.put(() => {
                                uploadPixels(gl.SRGB8_ALPHA8, source, true);
                                gl.generateMipmap(gl.TEXTURE_2D);
                            }),
                        catch: (error) => new Cause.UnknownError(error),
                    }).pipe(Effect.tapError(Effect.logError), Effect.isSuccess),
                draw: (
                    painter: CanvasRenderingContext2D,
                    delta: number,
                    { frame, places, presses, influence: influenceLook, layers: looks }: { readonly frame: Values; readonly places: readonly (readonly number[])[]; readonly presses: readonly (readonly number[])[]; readonly influence: Look; readonly layers: readonly Drawing[] },
                ) => {
                    const pictureUniforms = [...pictures].flatMap(([index, picture]) => [[`picture${index}Frame`, picture.get()] as const, [`picture${index}Place`, places[index] ?? WHOLE] as const]);
                    const shared: Values = { ...frame, ...Record.fromEntries(pictureUniforms), pressRows: pressImage.fill(presses, () => uploadNumbers([gl.RGBA32F, gl.RGBA, 4], presses)) };
                    const influenceRun = run(stirs, shared, influenceLook, delta);
                    const layerUniforms: Values = { ...shared, influenceFrame: influenceRun.uniforms['drawingFrame'] ?? calmImage.get() };
                    const composite = Array.zip(drawings, looks).reduce<{ readonly works: boolean; readonly source: Values; readonly uniforms: Values }>(
                        (before, [{ stages, ramp, records }, look], index) => {
                            const rampRows = ramp.fill(look.ramp.content, () => uploadPixels(gl.RGBA, look.ramp.paint(), false));
                            const recordRows = stages.some(({ inputs }) => 'recordRows' in inputs) ? records.fill(look.records, () => uploadNumbers([gl.RG32F, gl.RG, 2], look.records)) : records.get();
                            const { uniforms, works } = run(stages, { ...layerUniforms, ...before.source, rampRows, recordRows, 'layerValues.over': globalThis.Number(index > 0), 'layerValues.beneath': globalThis.Number(index < looks.length - 1) }, look, delta);
                            return { works: before.works || works, source: { sourceFrame: uniforms['drawingFrame'], sourcePlace: WHOLE }, uniforms };
                        },
                        { works: influenceRun.works, source: { sourceFrame: pictures.get(0)?.get() ?? calmImage.get(), sourcePlace: places[0] ?? WHOLE }, uniforms: layerUniforms },
                    );
                    const { uniformVersions: before, fence } = MutableRef.get(surfaceState);
                    const own = selectUniforms(finish, composite.uniforms);
                    const uniformVersions = versions(own);
                    const hasChanged = !Equal.equals(uniformVersions, before);
                    const behind = fence !== null && gl.getSyncParameter(fence, gl.SYNC_STATUS) === gl.UNSIGNALED;
                    gl.deleteSync(hasChanged ? fence : null);
                    MutableRef.set(surfaceState, { uniformVersions, fence: hasChanged ? present(painter, size, finish, own) : fence });
                    return { works: hasChanged || composite.works, behind };
                },
            };
        }),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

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
