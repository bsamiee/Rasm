using System.Collections.Frozen;
using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using BitFaster.Caching;
using Metal;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Metal.Reconstruction;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What the frames of one moving view left for the next, for steps that gather light or motion over time. Hold one for each view and dispose of it with the view")]
public sealed class TemporalHistory : IDisposable {
    private readonly Lock _gate = new();
    private Option<ImmutableList<(object Key, IDisposable State)>> _steps = Some(ImmutableList<(object Key, IDisposable State)>.Empty);
    private Option<(nint Handle, MPSCommandBuffer Commands)> _lent;
    private int _taken;
    private uint _frames;
    private uint _first;
    private bool _whole;

    [Description("Opens the next frame. It goes on from the last unless that one failed, or stands in a buffer of a host that nobody has committed while this one goes into another")]
    internal Fin<TemporalFrame> Begin(int steps, bool reset, Option<IMTLCommandBuffer> lent) {
        Option<(nint Handle, MPSCommandBuffer Commands)> last;
        Fin<TemporalFrame> begun;
        lock (_gate) {
            last = _lent;
            begun = _steps.ToFin(Error.New(new ObjectDisposedException(nameof(TemporalHistory)))).Map(_ => {
                bool dropped = last.Exists(held => held.Commands.Status is MTLCommandBufferStatus.NotEnqueued && lent.Map(static next => (nint)next.Handle) != Some(held.Handle));
                bool continues = _whole && !dropped && !reset && steps == _taken;
                (_taken, _whole, _frames) = (steps, true, _frames + 1u);
                _first = continues ? _first : _frames;
                return new TemporalFrame(this, _frames, continues);
            });
            _lent = begun.IsSucc ? lent.Map(static next => ((nint)next.Handle, new MPSCommandBuffer(next))) : None;
        }

        return last.Iter(static held => held.Commands.Dispose()).Return(begun);
    }

    internal Fin<(Lifetime<T> State, bool Kept)> Step<TKey, T>(int index, TKey key, Func<TKey, Fin<T>> create) where TKey : notnull where T : IDisposable {
        lock (_gate)
            return _steps.ToFin(Error.New(new ObjectDisposedException(nameof(TemporalHistory)))).Bind(steps =>
                index < steps.Count && steps[index] is { State: Scoped<T> held } step && key.Equals(step.Key)
                    ? Fin.Succ((held.CreateLifetime(), true))
                    : create(key).Map(made => {
                        Scoped<T> state = new(made);
                        toSeq(steps.Skip(index)).Iter(static replaced => replaced.State.Dispose());
                        _steps = Some(steps.GetRange(0, index).Add((key, state)));
                        return (state.CreateLifetime(), false);
                    }));
    }

    [Description("Pixels to move the whole picture right and down in the next frame, at most half a pixel either way. No frame repeats another, so a view at rest goes on filling its pixels")]
    public Vector2 Jitter {
        get {
            lock (_gate)
                return NativeMethods.reconstruction_jitter(_frames);
        }
    }

    [Description("States how a frame ended. A failure reaches the frames that went on from it, and none that started afresh since")]
    internal Unit Ended(uint frame, bool completed) {
        Option<(nint Handle, MPSCommandBuffer Commands)> held;
        lock (_gate) {
            _whole &= completed || frame < _first;
            held = _lent.Filter(_ => frame == _frames);
            _lent = held.IsSome ? None : _lent;
        }

        return held.Iter(static last => last.Commands.Dispose());
    }

    public void Dispose() {
        Option<ImmutableList<(object Key, IDisposable State)>> steps;
        Option<(nint Handle, MPSCommandBuffer Commands)> held;
        lock (_gate)
            (steps, held, _steps, _lent) = (_steps, _lent, None, None);
        steps.Iter(static made => toSeq(made).Iter(static step => step.State.Dispose()));
        held.Iter(static last => last.Commands.Dispose());
    }
}

internal sealed class TemporalFrame(TemporalHistory history, uint number, bool continues) {
    private int _step;

    internal bool Continues => continues;

    internal Fin<(Lifetime<T> State, bool Continues)> Step<TKey, T>(TKey key, Func<TKey, Fin<T>> create) where TKey : notnull where T : IDisposable
        => history.Step(_step++, key, create).Map(found => (found.State, found.Kept && continues));

    internal Unit Ended(bool completed) => history.Ended(number, completed);
}

[Description("Time a step last drew, by its own clock")]
internal sealed class StepClock : IDisposable {
    private double _seconds;

    internal double Passed(double seconds, bool continues) {
        double before = Interlocked.Exchange(ref _seconds, seconds);
        return continues ? double.Abs(seconds - before) : 0d;
    }

    public void Dispose() { }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class ReconstructedPicture {
    internal static IO<Unit> Encode(CommandScope scope, Picture.Reconstructed pass, MPSImage source, MPSImage destination)
        => pass.Method switch {
            ViewReconstruction.Accumulated layer => AccumulatedPicture.Encode(scope, pass, layer, source, destination),
            ViewReconstruction.Refined view => AccumulatedPicture.Refined(scope, pass, view, source, destination),
            ViewReconstruction.Spatial { ColorMode: var mode } => Scaled(scope, pass, destination, _ => new reconstruction_frame {
                color_mode = mode switch {
                    UpscaleColorMode.Perceptual => reconstruction_color_mode.perceptual,
                    UpscaleColorMode.Linear => reconstruction_color_mode.linear,
                    UpscaleColorMode.Hdr => reconstruction_color_mode.hdr,
                },
            }),
            ViewReconstruction.Temporal frame => Scaled(scope, pass, destination, at => Moving(frame, at), frame.Guides, exposure: frame.Exposure),
            ViewReconstruction.Interpolated { Frame: var frame } between => Scaled(scope, pass, destination, at => Moving(frame, at), between: Some(between), exposure: frame.Exposure),
        };

    // --- [SCALING]

    private static reconstruction_frame Moving(ViewReconstruction.Temporal frame, Func<Option<Picture>, nint> at) {
        Rectangle filled = frame.Filled.IfNone(default(Rectangle));
        return new() {
            depth = (void*)at(frame.Depth), motion = (void*)at(frame.Motion), exposure = (void*)at(frame.Exposure), reactive = (void*)at(frame.Reactive),
            view = frame.View, vectors = frame.Vectors, pre_exposure = frame.PreExposure, exposed = frame.Exposed.Flag, motion_jittered = frame.MotionJittered.Flag,
            content = new() { x = (uint)filled.X, y = (uint)filled.Y, width = (uint)filled.Width, height = (uint)filled.Height },
        };
    }

    private static IO<Unit> Scaled(CommandScope scope, Picture.Reconstructed pass, MPSImage destination, Func<Func<Option<Picture>, nint>, reconstruction_frame> described,
        Option<TemporalDenoiseGuides> guides = default, Option<ViewReconstruction.Interpolated> between = default, Option<Picture> exposure = default)
        => from read in PictureDigest.Inputs(pass).Distinct().MapM(input => exposure.Filter(stated => ReferenceEquals(stated, input))
               .Match(Some: stated => Exposure(scope, stated), None: () => scope.Texture(input)).Map(texture => (Input: input, Texture: texture)))
           from held in scope.Step(Layer(pass), () => Opened(scope.Renderer.Device))
           from encoded in IO.lift(() => {
               FrozenDictionary<KernelResource, IMTLTexture> textures = read.ToFrozenDictionary(static row => row.Input, static row => row.Texture);
               IMTLTexture output = destination.Texture;
               CommandStream stream = scope.Stream.Settled();
               ignore(stream.Spent(new WorkKey(pass.Method.GetType().Name), (double)pass.Extent.Width * pass.Extent.Height));
               ignore(stream.Resources.Lent(read.Map(static row => row.Texture).Add(output)));
               return held.State.Retained(scaler => {
                   reconstruction_guides surfaces = guides.Map(stated => new reconstruction_guides {
                       diffuse_albedo = (void*)At(stated.DiffuseAlbedo), specular_albedo = (void*)At(stated.SpecularAlbedo), normal = (void*)At(stated.Normal),
                       roughness = (void*)At(stated.Roughness), reflections = (void*)At(stated.Reflections), strength = (void*)At(stated.Strength), overlay = (void*)At(stated.Overlay),
                   }).IfNone(default(reconstruction_guides));
                   reconstruction_interval interval = between.Map(stated => new reconstruction_interval {
                       previous = (void*)At(stated.Previous), overlay = (void*)At(stated.Overlay.Map(static shown => shown.Picture)), distortion = (void*)At(stated.Distortion),
                       seconds = (float)stated.Interval.TotalSeconds, overlay_composited = stated.Overlay.Exists(static shown => shown.Composited).Flag,
                   }).IfNone(default(reconstruction_interval));
                   reconstruction_frame frame = described(At) with {
                       color = (void*)At(pass.Input),
                       output = (void*)(nint)output.Handle,
                       reset = (!held.Continues).Flag,
                       guides = guides.IsSome ? &surfaces : null,
                       interval = between.IsSome ? &interval : null,
                   };
                   void* error = null;
                   return NativeMethods.reconstruction_scaler_encode((reconstruction_scaler*)scaler, &frame, (void*)(nint)stream.RootCommandBuffer.Handle, resources: null, &error)
                       .Answered(error, pass.Method.GetType().Name);
               });

               nint At(Option<Picture> picture) => picture.Map(chosen => (nint)textures[chosen].Handle).IfNone(0);
           })
           select encoded;

    private static Fin<NativeResource> Opened(IMTLDevice device) {
        reconstruction_scaler* made = null;
        void* error = null;
        Fin<Unit> opened = NativeMethods.reconstruction_scaler_create((void*)(nint)device.Handle, &made, &error).Answered(error, nameof(reconstruction_scaler));
        nint address = (nint)made;
        return opened.Map(_ => new NativeResource(address, static held => NativeMethods.reconstruction_scaler_destroy((reconstruction_scaler*)held)));
    }

    private static IO<IMTLTexture> Exposure(CommandScope scope, Picture exposure)
        => scope.Image(exposure).Bind(image => image.Texture is { Width: 1, Height: 1, PixelFormat: MTLPixelFormat.R16Float } ready
            ? IO.pure(ready)
            : from texture in scope.Rented(static () => new() {
                PixelFormat = MTLPixelFormat.R16Float, Width = 1, Height = 1, Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite, StorageMode = MTLStorageMode.Private,
            })
              from wrapped in scope.Wrap(texture)
              from texel in IO.lift(PixelExtent.Validated(1, 1))
              from sampled in PictureOperations.Resized(scope, image, texel)
              from converted in scope.Dispatch(new KernelRecord(ShaderFunction.ImagingPresentCopy), wrapped, [sampled])
              select texture);

    internal static object Layer(Picture.Reconstructed pass)
        => (pass.Method.GetType(), pass.Input switch {
            Picture.Generated { Generator: SurfacePicture drawn } => (drawn.Work.Value?.GetType(), drawn.View.Stream),
            Picture.Generated { Generator: var generator } => generator.GetType(),
            Picture.Kernel { Run.Function: var function, Output: var output } => (function, output),
            Picture.Guide { Role: var role } => role,
            Picture input => (object)input.GetType(),
        });
}

internal static unsafe class AccumulatedPicture {
    internal static IO<Unit> Encode(CommandScope scope, Picture.Reconstructed pass, ViewReconstruction.Accumulated layer, MPSImage source, MPSImage destination)
        => from extent in IO.lift(destination.Dimensions)
           from recorded in scope.Record(PlannedOperation.Of(nameof(Planners.reconstruction_history_plan), Record(layer), reconstruction_history_role.picture, [
               (reconstruction_history_role.light, source), (reconstruction_history_role.depth, layer.Depth), (reconstruction_history_role.normal, layer.Normal), (reconstruction_history_role.diffuse_albedo, layer.DiffuseAlbedo),
               (reconstruction_history_role.specular_albedo, layer.SpecularAlbedo), (reconstruction_history_role.reflected, layer.Mirrored.Map(static mirrored => mirrored.Light)),
               (reconstruction_history_role.reflections, layer.Mirrored.Bind(static mirrored => mirrored.Distances)), (reconstruction_history_role.roughness, layer.Mirrored.Bind(static mirrored => mirrored.Roughness)),
               .. Moving(layer.Motion),
           ]).Following(follows: true, ReconstructedPicture.Layer(pass)), extent, destination)
           select unit;

    internal static IO<Unit> Refined(CommandScope scope, Picture.Reconstructed pass, ViewReconstruction.Refined view, MPSImage moving, MPSImage destination)
        => from extent in IO.lift(destination.Dimensions)
           from recorded in scope.Record(PlannedOperation.Of(nameof(Planners.reconstruction_refinement_plan),
               new reconstruction_refinement { jitter = view.Jitter, frame = view.Frame, samples = view.Samples, settled = view.Settled },
               reconstruction_refinement_role.picture, [(reconstruction_refinement_role.moving, moving), (reconstruction_refinement_role.light, view.Light)]).Following(follows: true, ReconstructedPicture.Layer(pass)), extent, destination)
           select unit;

    internal static PlannedOperation Moved(CameraVelocity moved)
        => PlannedOperation.Of(nameof(Planners.reconstruction_history_plan),
            Record(new ViewReconstruction.Accumulated(moved.Depth, new CameraMotion(moved.Current, moved.Previous), NodaTime.Duration.Zero)), reconstruction_history_role.motion, [(reconstruction_history_role.depth, moved.Depth)]);

    // --- [INPUTS]

    private static Seq<(reconstruction_history_role Role, PlannedSource Source)> Moving(SurfaceMotion motion)
        => motion switch {
            Picture vectors => [(reconstruction_history_role.motion, vectors)],
            CameraMotion cameras => [
                (reconstruction_history_role.changes, cameras.Changes), (reconstruction_history_role.identifiers, cameras.Moved.Map(static moved => moved.Identifiers)),
                .. cameras.Moved.Map(static held => held.Objects).Filter(static rows => !rows.IsEmpty).Map(static rows => (reconstruction_history_role.objects, new PlannedSource(Rows(rows)))).ToSeq(),
            ],
        };

    private static KernelRows Rows(Seq<ObjectMotion> objects)
        => KernelRows.Of<reconstruction_object_motion>([.. objects.OrderBy(static moved => moved.First).Select(static moved => new reconstruction_object_motion {
            previous_from_current = moved.PreviousFromCurrent, first = moved.First, count = moved.Count, reactivity = moved.Reactivity,
        })]);

    // --- [SETTINGS]

    [Description("How the mean of a stream goes on from the frame drawn so many seconds before")]
    internal static reconstruction_accumulation Averaged(Accumulation settings, double seconds)
        => new() {
            interval = (float)seconds, half_life = settings.HalfLife.Map(static time => (float)time.TotalSeconds).IfNone(float.PositiveInfinity),
            response = (float)settings.Response.TotalSeconds, clip = settings.Clip, certainty = settings.Certainty, separation = settings.Separation,
            turn = (float)settings.Turn.Radians, exposure = 1f,
        };

    private static reconstruction_frame_history Record(ViewReconstruction.Accumulated layer) {
        Accumulation settings = layer.Settings;
        return new reconstruction_frame_history {
            accumulation = Averaged(settings, layer.Interval.TotalSeconds) with { exposure = layer.Exposure },
            view = layer.Motion switch {
                Picture => new reconstruction_frame_motion { current = new shading_camera_view { depth = ShaderTypes.Metered } },
                CameraMotion cameras => new reconstruction_frame_motion {
                    current = cameras.Current.Metric() with { jitter = cameras.Jitter }, previous = cameras.Previous.Parameters(),
                    objects = cameras.Moved.Map(static moved => (uint)moved.Objects.Count).IfNone(0u),
                },
            },
            motion = layer.Vectors, frames = settings.Frames, settled = settings.Settled, rounds = (uint)settings.Rounds, antialiasing = (float)layer.Antialiasing.TotalSeconds,
        };
    }
}
