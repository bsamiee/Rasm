import { Array, Cache, Cause, Context, Effect, Function, Layer, RcRef, Record, Ref, Stream } from 'effect';
import { type ProgramInfo, bindFramebufferInfo, createFramebufferInfo, createProgramInfoAsync, createTexture, setUniforms } from 'twgl.js';
import { ToneMap } from '#/programs/tone-map';

// --- [TYPES] ---------------------------------------------------------------------------

interface Pass {
    readonly fragment: string;
    readonly scale: number;
    readonly steps: number | 'halving';
    readonly initial: readonly [number, number, number, number];
    readonly levels: boolean;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const offsets = (steps: Pass['steps'], width: number, height: number): readonly number[] => {
    const halvings = Math.ceil(Math.log2(Math.max(width, height)));
    return steps === 'halving' ? [0, ...Array.makeBy(halvings, (index) => 2 ** (halvings - 1 - index))] : Array.makeBy(steps, Function.identity);
};

const open = Effect.gen(function* () {
    const canvas = new OffscreenCanvas(1, 1);
    const gl = yield* Effect.acquireRelease(Effect.fromNullishOr(canvas.getContext('webgl2', { antialias: false, depth: false, powerPreference: 'low-power' })), (held) => Effect.sync(() => held.getExtension('WEBGL_lose_context')?.loseContext()));
    yield* Effect.fromNullishOr(gl.getExtension('EXT_color_buffer_half_float') ?? gl.getExtension('EXT_color_buffer_float'));
    const colorSpace: PredefinedColorSpace = matchMedia('(color-gamut: p3)').matches ? 'display-p3' : 'srgb';
    Object.assign(gl, { drawingBufferColorSpace: colorSpace, unpackColorSpace: colorSpace });

    const programs = yield* Cache.make({
        capacity: Number.POSITIVE_INFINITY,
        lookup: (fragment: string) => Effect.tryPromise({ try: () => createProgramInfoAsync(gl, [ToneMap.vertex, fragment], { errorCallback: Function.constVoid }), catch: (error) => new Cause.UnknownError(error) }).pipe(Effect.catch((error) => (gl.isContextLost() ? Effect.never : Effect.die(error)))),
    });

    const texture = (min: GLenum, mag: GLenum) =>
        Effect.acquireRelease(
            Effect.sync(() => createTexture(gl, { width: 1, height: 1, min, mag, wrap: gl.CLAMP_TO_EDGE, auto: false })),
            (held) => Effect.sync(() => gl.deleteTexture(held)),
        );

    const target = (initial: Pass['initial'], width: number, height: number) =>
        Effect.acquireRelease(
            Effect.sync(() => {
                const info = createFramebufferInfo(gl, [{ internalFormat: gl.RGBA16F, min: gl.LINEAR_MIPMAP_LINEAR, mag: gl.LINEAR, wrap: gl.CLAMP_TO_EDGE, auto: false }], width, height);
                gl.clearBufferfv(gl.COLOR, 0, initial);
                gl.generateMipmap(gl.TEXTURE_2D);
                return { info, texture: info.attachments[0] };
            }),
            ({ info }) =>
                Effect.sync(() => {
                    gl.deleteFramebuffer(info.framebuffer);
                    info.attachments.forEach((attachment) => gl.deleteTexture(attachment));
                }),
        );

    const paint = (program: ProgramInfo, values: Record.ReadonlyRecord<string, unknown>) => {
        gl.useProgram(program.program);
        setUniforms(program, values);
        gl.drawArrays(gl.TRIANGLES, 0, 3);
    };

    const upload = (held: WebGLTexture, image: TexImageSource) =>
        Effect.try({
            try: () => {
                gl.bindTexture(gl.TEXTURE_2D, held);
                gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true);
                gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, image);
                gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
                gl.generateMipmap(gl.TEXTURE_2D);
            },
            catch: (error) => new Cause.UnknownError(error),
        });

    const stage = Effect.fnUntraced(function* ({ initial, scale, steps, levels, fragment }: Pass, width: number, height: number) {
        const program = yield* Cache.get(programs, fragment);
        const size = [Math.max(1, Math.round(width * scale)), Math.max(1, Math.round(height * scale))] as const;
        const last = yield* target(initial, ...size);
        const next = 'previousFrame' in program.uniformSetters ? yield* target(initial, ...size) : last;
        return { program, size, levels, steps: offsets(steps, ...size), last, next };
    });

    return {
        colorSpace,
        lost: Stream.runHead(Stream.fromEventListener(canvas, 'webglcontextlost')),
        surface: Effect.fnUntraced(function* ({ passes, fragment, width, height }: { readonly passes: readonly Pass[]; readonly fragment: string; readonly width: number; readonly height: number }) {
            const finish = yield* Cache.get(programs, fragment);
            const ramp = yield* texture(gl.LINEAR, gl.LINEAR);
            const records = yield* texture(gl.NEAREST, gl.NEAREST);
            const pictures = yield* Effect.replicateEffect(texture(gl.LINEAR_MIPMAP_LINEAR, gl.LINEAR), 4);
            const stages = yield* Effect.forEach(passes, (pass) => stage(pass, width, height), { concurrency: 'unbounded' });
            const current = yield* Ref.make(stages);
            const shared = { rampRows: ramp, recordRows: records, ...Record.fromIterableWith(pictures.entries(), ([index, image]) => [`pictureFrame${index}`, image]) };
            return {
                evolves: Array.zip(passes, stages).some(([{ steps }, { last, next }]) => last !== next && steps !== 'halving'),
                timed: [finish, ...stages.map(({ program }) => program)].some(({ uniformSetters }) => 'frameValues.time' in uniformSetters),
                ramp: (image: TexImageSource) => upload(ramp, image),
                picture: (image: TexImageSource, index: number) => Effect.forEach(Array.fromNullishOr(pictures[index]), (held) => upload(held, image), { discard: true }),
                records: (rows: readonly (readonly number[])[]) =>
                    Effect.sync(() => {
                        gl.bindTexture(gl.TEXTURE_2D, records);
                        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RG32F, (rows[0]?.length ?? 0) / 2, rows.length, 0, gl.RG, gl.FLOAT, new Float32Array(rows.flat()));
                    }),
                draw: Effect.fnUntraced(function* (painter: CanvasRenderingContext2D, values: Record.ReadonlyRecord<string, unknown>, finishing: Record.ReadonlyRecord<string, unknown>) {
                    const { canvas: into } = painter;
                    const [known, drawn] = Array.mapAccum(yield* Ref.get(current), shared, (before: Record.ReadonlyRecord<string, unknown>, { program, size, levels, steps, ...frames }, index) => {
                        const { last, next } = steps.reduce((pair, step) => {
                            bindFramebufferInfo(gl, pair.next.info);
                            paint(program, { ...values, ...before, 'frameValues.extent': size, 'frameValues.step': step, previousFrame: pair.last.texture });
                            return { last: pair.next, next: pair.last };
                        }, frames);
                        Array.fromNullishOr(levels ? last.texture : null).forEach((leveled) => {
                            gl.bindTexture(gl.TEXTURE_2D, leveled);
                            gl.generateMipmap(gl.TEXTURE_2D);
                        });
                        return [
                            { ...before, [`passFrame${index}`]: last.texture, previousFrame: last.texture },
                            { program, size, levels, steps, last, next },
                        ];
                    });
                    yield* Ref.set(current, drawn);
                    const reach = { width: Math.max(canvas.width, into.width), height: Math.max(canvas.height, into.height) };
                    yield* reach.width === canvas.width && reach.height === canvas.height ? Effect.void : Effect.sync(() => Object.assign(canvas, reach));
                    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
                    gl.viewport(0, 0, into.width, into.height);
                    paint(finish, { ...finishing, ...known, 'frameValues.extent': [into.width, into.height] });
                    Object.assign(painter, { globalCompositeOperation: 'copy' }).drawImage(canvas, 0, canvas.height - into.height, into.width, into.height, 0, 0, into.width, into.height);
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
