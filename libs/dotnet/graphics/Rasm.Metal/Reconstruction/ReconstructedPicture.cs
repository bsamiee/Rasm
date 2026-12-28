using System.Collections.Frozen;
using System.Drawing;
using System.Numerics;
using Metal;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Reconstruction;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class ReconstructedPicture {
    private delegate Fin<Unit> Native(nint state, bool continues, Func<Option<Picture>, nint> at, nint output, nint commands);

    internal static IO<Unit> Encode(CommandScope scope, Picture.Reconstructed pass, MPSImage source, MPSImage destination)
        => pass.Method switch {
            ViewReconstruction.Accumulated layer => AccumulatedPicture.Encode(scope, pass, layer, source, destination),
            ViewReconstruction.Illuminated light => Encoded(scope, pass, destination, Opened<reconstruction_light_filter>(
                &NativeMethods.reconstruction_light_filter_create, &NativeMethods.reconstruction_light_filter_destroy), Lit(pass, light)),
            ViewReconstruction.Spatial { ColorMode: var mode } => Scaled(scope, pass, destination, _ => new reconstruction_frame {
                color_mode = mode switch {
                    UpscaleColorMode.Perceptual => reconstruction_color_mode.perceptual,
                    UpscaleColorMode.Linear => reconstruction_color_mode.linear,
                    UpscaleColorMode.Hdr => reconstruction_color_mode.hdr,
                },
            }),
            ViewReconstruction.Temporal frame => Scaled(scope, pass, destination, at => Moving(frame, frame.Guides.Map(static guides => guides.View), at), frame.Guides, exposure: frame.Exposure),
            ViewReconstruction.Interpolated { Frame: var frame } between => Scaled(scope, pass, destination, at => Moving(frame, Some(between.View), at), between: Some(between), exposure: frame.Exposure),
        };

    // --- [SCALING]

    private static reconstruction_frame Moving(ViewReconstruction.Temporal frame, Option<(Matrix4x4 WorldToView, Matrix4x4 ViewToClip)> view, Func<Option<Picture>, nint> at) {
        Rectangle filled = frame.Filled.IfNone(default(Rectangle));
        (Matrix4x4 worldToView, Matrix4x4 viewToClip) = view.IfNone((Matrix4x4.Identity, Matrix4x4.Identity));
        return new() {
            depth = (void*)at(frame.Depth), motion = (void*)at(frame.Motion), exposure = (void*)at(frame.Exposure), reactive = (void*)at(frame.Reactive),
            world_to_view = worldToView, view_to_clip = viewToClip, jitter = frame.Jitter, motion_scale = frame.MotionScale, pre_exposure = frame.PreExposure,
            content = new() { x = (uint)filled.X, y = (uint)filled.Y, width = (uint)filled.Width, height = (uint)filled.Height },
            depth_reversed = frame.DepthReversed.Flag, motion_jittered = frame.MotionJittered.Flag,
        };
    }

    private static IO<Unit> Scaled(CommandScope scope, Picture.Reconstructed pass, MPSImage destination, Func<Func<Option<Picture>, nint>, reconstruction_frame> described,
        Option<TemporalDenoiseGuides> guides = default, Option<ViewReconstruction.Interpolated> between = default, Option<Picture> exposure = default)
        => Encoded(scope, pass, destination, Opened<reconstruction_scaler>(&NativeMethods.reconstruction_scaler_create, &NativeMethods.reconstruction_scaler_destroy),
            (state, continues, at, output, commands) => {
                reconstruction_guides surfaces = guides.Map(held => new reconstruction_guides {
                    diffuse_albedo = (void*)at(held.DiffuseAlbedo), specular_albedo = (void*)at(held.SpecularAlbedo), normal = (void*)at(held.Normal), roughness = (void*)at(held.Roughness),
                    hit_distance = (void*)at(held.HitDistance), strength = (void*)at(held.Strength), overlay = (void*)at(held.Overlay),
                }).IfNone(default(reconstruction_guides));
                reconstruction_interval interval = between.Map(held => new reconstruction_interval {
                    previous = (void*)at(held.Previous), overlay = (void*)at(held.Overlay.Map(static shown => shown.Picture)), distortion = (void*)at(held.Distortion),
                    seconds = (float)held.Interval.TotalSeconds, overlay_composited = held.Overlay.Exists(static shown => shown.Composited).Flag,
                }).IfNone(default(reconstruction_interval));
                reconstruction_frame frame = described(at) with {
                    color = (void*)at(pass.Input),
                    output = (void*)output,
                    reset = (!continues).Flag,
                    guides = guides.IsSome ? &surfaces : null,
                    interval = between.IsSome ? &interval : null,
                };
                void* error = null;
                return NativeMethods.reconstruction_scaler_encode((reconstruction_scaler*)state, &frame, (void*)commands, null, &error).Answered(error, pass.Method.GetType().Name);
            }, exposure);

    // --- [LIGHT]

    private static Native Lit(Picture.Reconstructed pass, ViewReconstruction.Illuminated light)
        => (state, continues, at, output, commands) => {
            reconstruction_light stated = new() {
                diffuse = new() { light = (void*)at(pass.Input), albedo = (void*)at(light.Albedo) },
                specular = new() { light = (void*)at(light.Specular.Map(static layer => layer.Light)), albedo = (void*)at(light.Specular.Bind(static layer => layer.Albedo)) },
                depth = (void*)at(light.Depth), normal = (void*)at(light.Normal), motion = (void*)at(light.Motion), output = (void*)output,
                input_scale = light.InputScale, depth_tolerance = (float)light.DepthTolerance.Meters, normal_exponent = light.NormalExponent,
                luminance_tolerance = light.LuminanceTolerance, renewal = light.Renewal, rounds = (uint)light.Rounds, reset = (!continues).Flag,
            };
            void* error = null;
            return NativeMethods.reconstruction_light_filter_encode((reconstruction_light_filter*)state, &stated, (void*)commands, null, &error).Answered(error, pass.Method.GetType().Name);
        };

    // --- [FRAMES]

    private static Func<IMTLDevice, Fin<NativeResource>> Opened<T>(delegate*<void*, T**, void**, scheduling_status> create, delegate*<T*, void> destroy) where T : unmanaged {
        (nint make, nint end) = ((nint)create, (nint)destroy);
        return device => {
            T* made = null;
            void* error = null;
            Fin<Unit> opened = ((delegate*<void*, T**, void**, scheduling_status>)make)((void*)(nint)device.Handle, &made, &error).Answered(error, typeof(T).Name);
            nint address = (nint)made;
            return opened.Map(_ => new NativeResource(address, held => ((delegate*<T*, void>)end)((T*)held)));
        };
    }

    private static IO<Unit> Encoded(CommandScope scope, Picture.Reconstructed pass, MPSImage destination, Func<IMTLDevice, Fin<NativeResource>> open, Native encode, Option<Picture> exposure = default)
        => from read in PictureDigest.Inputs(pass).Distinct().MapM(input => exposure.Filter(stated => ReferenceEquals(stated, input))
               .Match(Some: stated => Exposure(scope, stated), None: () => scope.Texture(input)).Map(texture => (Input: input, Texture: texture)))
           from held in scope.Step(Layer(pass), () => open(scope.Renderer.Device))
           from encoded in IO.lift(() => {
               FrozenDictionary<KernelResource, IMTLTexture> textures = read.ToFrozenDictionary(static row => row.Input, static row => row.Texture);
               IMTLTexture output = destination.Texture;
               CommandStream stream = scope.Stream.Settled();
               ignore(stream.Spent(new WorkKey(pass.Method.GetType().Name), (double)pass.Extent.Width * pass.Extent.Height));
               ignore(stream.Resources.Lent(read.Map(static row => row.Texture).Add(output)));
               return held.State.Retained(state => encode(state, held.Continues, picture => picture.Map(chosen => (nint)textures[chosen].Handle).IfNone(0),
                   (nint)output.Handle, (nint)stream.RootCommandBuffer.Handle));
           })
           select encoded;

    private static IO<IMTLTexture> Exposure(CommandScope scope, Picture exposure)
        => scope.Image(exposure).Bind(image => image.Texture is { Width: 1, Height: 1, PixelFormat: MTLPixelFormat.R16Float } ready
            ? IO.pure(ready)
            : from texture in scope.Rented(static () => new() {
                PixelFormat = MTLPixelFormat.R16Float, Width = 1, Height = 1, Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite, StorageMode = MTLStorageMode.Private,
            })
              from wrapped in scope.Wrap(texture)
              from texel in IO.lift(PixelExtent.Validated(1, 1))
              from sampled in Resampling.Bilinear(scope, image, texel)
              from converted in scope.Dispatch(new KernelRecord(ShaderFunction.PresentCopy), wrapped, [sampled])
              select texture);

    internal static object Layer(Picture.Reconstructed pass)
        => (pass.Method.GetType(), pass.Input switch {
            Picture.Generated { Field: var field } => field.GetType(),
            Picture.Kernel { Run.Kernel: var kernel, Output: var output } => (kernel.Library, kernel.Entry, output),
            Picture.Guide { Role: var role } => role,
            Picture input => (object)input.GetType(),
        });
}

internal static unsafe class AccumulatedPicture {
    internal static IO<Unit> Encode(CommandScope scope, Picture.Reconstructed pass, ViewReconstruction.Accumulated layer, MPSImage source, MPSImage destination)
        => from extent in IO.lift(destination.Dimensions)
           from guides in Guides(layer).MapM(guide => scope.Image(guide.Picture).Map(image => Given(guide.Role, image.Texture)))
           from objects in (layer.Motion is CameraMotion { Moved: var moved } ? moved.Map(static held => held.Objects).Filter(static rows => !rows.IsEmpty).ToSeq() : [])
               .MapM(rows => Rows(scope, rows))
           from stream in scope.Kept(ReconstructedPicture.Layer(pass))
           from recorded in scope.Record([Planned(layer, extent, history_role.picture, destination, [Given(history_role.light, source.Texture), .. guides, .. objects]) with { Stream = Some(stream) }], pass)
           select unit;

    internal static IO<Unit> Moved(CommandScope scope, Reprojection.Velocity moved, MPSImage depth, MPSImage motion)
        => from extent in IO.lift(motion.Dimensions)
           let layer = new ViewReconstruction.Accumulated(moved.Depth, new CameraMotion(moved.Current, moved.Previous), NodaTime.Duration.Zero)
           from recorded in scope.Record([Planned(layer, extent, history_role.motion, motion, [Given(history_role.depth, depth.Texture)])], moved)
           select unit;

    private static PlannedOperation Planned(ViewReconstruction.Accumulated layer, PixelExtent extent, history_role wanted, MPSImage destination, Seq<PlannedResource> given)
        => new(BundledNativeLibrary.Export(nameof(Planners.reconstruction_history_plan)), pins => (nint)pins.Of<Frame_history>(new[] { Record(layer) }), extent,
            given.Add(Given(wanted, destination.Texture) with { Filled = false })) { Wanted = 1UL << (int)wanted };

    // --- [INPUTS]

    private static PlannedResource Given(history_role role, IMTLResource resource) => new((uint)role, Some(resource), Filled: true);

    private static Seq<(history_role Role, Picture Picture)> Guides(ViewReconstruction.Accumulated layer)
        => (Seq((Role: history_role.depth, Picture: Some(layer.Depth)), (history_role.normal, layer.Normal), (history_role.diffuse_albedo, layer.DiffuseAlbedo),
                (history_role.specular_albedo, layer.SpecularAlbedo)) + layer.Motion switch {
                    Picture motion => Seq((Role: history_role.motion, Picture: Some(motion))),
                    CameraMotion cameras => Seq((Role: history_role.changes, Picture: cameras.Changes), (history_role.identifiers, cameras.Moved.Map(static moved => moved.Identifiers)),
                        (history_role.reflected, cameras.Mirrored.Map(static mirrored => mirrored.Light)),
                        (history_role.reflections, cameras.Mirrored.Bind(static mirrored => mirrored.Distances)),
                        (history_role.roughness, cameras.Mirrored.Bind(static mirrored => mirrored.Roughness))),
                })
            .Choose(static guide => guide.Picture.Map(picture => (guide.Role, Picture: picture)));

    private static IO<PlannedResource> Rows(CommandScope scope, Seq<ObjectMotion> objects)
        => IO.lift(() => Optional(scope.Renderer.Device.CreateBuffer<Object_motion>(
                [.. objects.OrderBy(static moved => moved.First).Select(static moved => new Object_motion {
                    previous_from_current = moved.PreviousFromCurrent, first = moved.First, count = moved.Count, reactivity = moved.Reactivity,
                })], MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, objects.Count)))
            .Map(buffer => Given(history_role.objects, scope.Stream.Resources.Hold(buffer)));

    // --- [SETTINGS]

    private static Frame_history Record(ViewReconstruction.Accumulated layer) {
        Accumulation settings = layer.Settings;
        return new Frame_history {
            accumulation = new metal_accumulation {
                interval = (float)layer.Interval.TotalSeconds, half_life = settings.HalfLife.Map(static time => (float)time.TotalSeconds).IfNone(float.PositiveInfinity),
                response = (float)settings.Response.TotalSeconds, clip = settings.Clip, certainty = settings.Certainty, separation = settings.Separation,
                turn = (float)settings.Turn.Radians, exposure = layer.Exposure,
            },
            view = layer.Motion switch {
                Picture => new Frame_motion { current = new shading_camera_view { depth = ShaderTypes.Metered } },
                CameraMotion cameras => new Frame_motion {
                    current = cameras.Current.Metric() with { jitter = cameras.Jitter }, previous = cameras.Previous.Parameters(),
                    objects = cameras.Moved.Map(static moved => (uint)moved.Objects.Count).IfNone(0u),
                },
            },
            motion = new motion_field { across = Vector2.UnitX, down = Vector2.UnitY, span = -1f, confident = 1u },
            frames = settings.Frames, settled = settings.Settled, rounds = (uint)settings.Rounds, antialiasing = (float)layer.Antialiasing.TotalSeconds,
        };
    }
}
