using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Film;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Films {
    private const uint Flicker = 6u;

    private static readonly FilmGate s_still = new(default, default) { Edge = default, Jump = default, Breathing = default };

    // --- [RECORDS]

    internal static unsafe Fin<Work> Table(ProceduralField.FilmTable table, PixelExtent extent) {
        Film_tables stages = Stages(table.Process, table.Working);
        return Work.Draw((table, extent), extent, (scope, _, destination) =>
            scope.Record([new PlannedOperation(BundledNativeLibrary.Export(nameof(Planners.imaging_film_table_plan)),
                pins => (nint)pins.Of<Film_tables>(new[] { stages }), extent,
                [new((uint)film_role.table, Some<IMTLResource>(destination.Texture), Filled: false)])], table).Map(static _ => unit));
    }

    private static Film_tables Stages(FilmProcess process, Gamut working) => new() {
        camera = process.Camera.Parameters(working), print = process.Print.Map(stage => stage.Parameters(working)).IfNone(default(Film_stage)),
        printing = process.Printing.Parameters(), projection = process.Projection.Parameters(), working = working.Parameters(),
    };

    internal static KernelRecord Grained(PositionalOperation.PictureGrain grain) {
        return KernelRecord.Of(bind => new Picture_grain {
            scan = grain.Scan.Map(plane => bind(plane)).IfNone(default(metal_table_texture)), chroma = grain.Chroma,
            crystals = grain.Stock.Grain.Parameters(), image = (film_image_code)grain.Stock.Image, ceiling = new Vector4(Ceiling(0), Ceiling(1), Ceiling(2), Ceiling(3)),
            grain = new Film_grain {
                frame = new Film_frame {
                    stage = film_stage_code.camera, index = unchecked((int)grain.Seed.Draw), reel = Reel(grain.Seed), pixel = (float)grain.Pixel.Micrometers, origin = grain.Origin.Parameters(),
                },
                amount = grain.Amount,
            },
        });

        float Ceiling(int layer) => grain.Stock.Layers.At(layer).Map(static held => held.Curve.Contrast * (held.Curve.Shoulder - held.Curve.Toe)).IfNone(0f);
    }

    private static uint Reel(HashSeed seed) => unchecked((uint)seed.Seed) ^ seed.Stream;

    // --- [STRIP]

    private static Film_gauge Gauge(FilmFrame frame, PixelExtent extent) {
        float width = (float)frame.Width.Micrometers;
        float height = width * extent.Height / extent.Width;
        return new() { picture = new Vector2(width, height), pitch = float.Max((float)frame.Pitch.Micrometers, height), rate = frame.Rate };
    }

    private static Film_frame Placed(FilmFrame frame, PixelExtent extent, Point origin, HashSeed seed)
        => FilmTypes.film_frame_shown(Gauge(frame, extent), (uint)extent.Width, (uint)extent.Height, 0d) with { index = frame.Index, reel = Reel(seed), origin = origin.Parameters() };

    private static Film_marks[] Marks(Seq<FilmWear> wear, float pitch)
        => [.. wear.Bind(held => held.Marks.Choose(marks => Mark(marks, marks.Density * held.Amount, pitch)))];

    private static Option<Film_marks> Mark(FilmMarks marks, float density, float pitch) {
        Film_marks scattered = new() {
            shape = marks.Shape.Code(), density = density, gathering = float.Min(marks.Gathering, 0.95f), burst = (float)marks.Burst.Micrometers, size = (float)marks.Size.Micrometers,
            size_spread = marks.SizeSpread, width = (float)marks.Width.Micrometers, taper = marks.Taper, roughness = marks.Roughness, angle = (float)marks.Angle.Radians,
            angle_spread = (float)marks.AngleSpread.Radians, curl = (float)marks.Curl.Radians, variation = marks.DepthSpread, depth = (float)marks.Depth.Micrometers, opacity = marks.Opacity,
            height = (float)marks.Height.Micrometers, shadow = marks.Shadow, seed = unchecked((uint)marks.Seed),
        };
        return marks.Place switch {
            FilmPlace.Strip => Some(scattered with { place = film_place_code.strip }).Filter(_ => density > 0f),
            FilmPlace.Gate => Some(scattered with { place = film_place_code.gate }).Filter(_ => density > 0f),
            FilmPlace.Single held => scattered with {
                place = film_place_code.strip,
                span = new Film_span { first = held.Frame },
                density = 0f,
                across = (float)held.Across.Micrometers,
                along = float.Clamp((float)held.Along.Micrometers / pitch, -0.5f, 0.5f),
            },
        };
    }

    private static Film_damage Aged(FilmWear wear) => new() {
        marking = new Film_marking { amount = 1f, lamp = wear.Lamp, defocus = wear.Defocus },
        fading = wear.Fading, unevenness = wear.Unevenness, unevenness_size = (float)wear.UnevennessSize.Micrometers,
    };

    [Description("Gate the film runs through. Hairs without a gate lie in one that holds the picture still and whole")]
    private static Film_gate Opened(Option<FilmGate> gate) {
        const float Whole = 2f;
        FilmGate held = gate.IfNone(s_still);
        return new() {
            marking = new Film_marking { amount = 1f, defocus = held.Defocus }, opening = gate.IsSome ? held.Opening : Whole,
            corner = (float)held.Corner.Micrometers, edge = (float)held.Edge.Micrometers,
            weave = new Vector2((float)held.Across.Micrometers, (float)held.Along.Micrometers), pace = held.Rate, jump = (float)held.Jump.Micrometers,
            breathing = (float)held.Breathing.Micrometers, focal_length = (float)held.FocalLength.Micrometers,
        };
    }

    // --- [WORN_PICTURES]

    internal static KernelRecord Damaged(PositionalOperation.PictureDamage damage) {
        Film_damage aged = Aged(damage.Wear);
        Film_frame placed = Placed(damage.Frame, damage.Extent, damage.Origin, damage.Seed);
        Film_marks[] marks = Marks([damage.Wear], placed.gauge.pitch);
        return KernelRecord.Of(aged with {
            marking = aged.marking with { frame = placed, marks = (uint)marks.Length },
            stock = FilmStock.Presets.Find(preset => preset.Value == damage.Stock).Map(static preset => Enum.Parse<film_stock_code>(preset.Key)).IfNone(film_stock_code.vision_2383),
        }).Called(ShaderFunction.ImagingFilmDamage).Joined<Film_marks>(marks);
    }

    internal static IO<Unit> Gated(Target target, ImageFilter.FilmGate shown) {
        Film_gate opened = Opened(shown.Gate);
        Film_frame placed = Placed(shown.Frame, shown.Extent, shown.Origin, shown.Seed);
        Film_marks[] marks = Marks(shown.Wear, placed.gauge.pitch);
        Film_gate gate = opened with { marking = opened.marking with { frame = placed, marks = (uint)marks.Length } };
        return target.Dispatch(new KernelRecord(ShaderFunction.ImagingFilmGate) {
            Buffers = [KernelRecord.Rows<byte>([.. MemoryMarshal.AsBytes(new ReadOnlySpan<Film_gate>(in gate)), .. MemoryMarshal.AsBytes<Film_marks>(marks)])],
        }, [Some(target.Source)]);
    }

    // --- [PHOTOGRAPHS]

    internal static IO<Unit> Photographed(Target target, ImageFilter.Film film) {
        Option<Picture> leak = film.Exposure switch {
            FilmExposureSource.SceneWithLeak held => Some(held.IntegratedLayerLeak),
            FilmExposureSource.Scene or FilmExposureSource.IntegratedLayers => None,
        };
        return leak.Traverse(target.Read).As().Bind(exposed => target.Scope.Record(nameof(Planners.imaging_film_plan), pins => Stated(pins, film), target.Extent,
            ((uint)film_role.picture, target.Destination), [((uint)film_role.scene, Some(target.Source)), ((uint)film_role.exposed, exposed)]));
    }

    private static Film_photograph Stated(PinnedMemory pins, ImageFilter.Film film) {
        FilmFrame frame = film.Frame;
        Film_gauge gauge = Gauge(frame, film.Extent);
        return new() {
            process = Stages(film.Process, film.Working), gauge = gauge, first = frame.Index, origin = film.Origin.Parameters(),
            exposure = new Film_exposure {
                light = film.Exposure is FilmExposureSource.IntegratedLayers ? film_light_code.layers : film_light_code.color,
                flicker = frame.Flicker * film.Seed.Use(Flicker, (uint)frame.Index).Swing,
            },
            width = (uint)film.Extent.Width, height = (uint)film.Extent.Height, finish = new Film_finish { color = frame.Color },
            camera = Strip(pins, frame.CameraGrain, frame.CameraWear, film.Seed, gauge.pitch), print = Strip(pins, frame.PrintGrain, frame.PrintWear, film.Seed, gauge.pitch),
            showing = Showing(pins, frame, gauge.pitch),
        };
    }

    private static unsafe Film_strip Strip(PinnedMemory pins, Vector3 grain, Option<FilmWear> wear, HashSeed seed, float pitch) {
        Option<FilmWear> worn = wear.Bind(static held => held.OnStrip());
        return new() {
            grain = grain, reel = Reel(seed), damage = (Film_damage*)worn.Map(held => (nint)pins.Of<Film_damage>(new[] { Aged(held) })).IfNone(0), wear = Worn(pins, worn.ToSeq(), pitch),
        };
    }

    private static unsafe Film_passage Showing(PinnedMemory pins, FilmFrame frame, float pitch) {
        Seq<FilmWear> hairs = frame.Wear.Choose(static held => held.InGate());
        return frame.Gate.IsSome || !hairs.IsEmpty
            ? new() { gate = pins.Of<Film_gate>(new[] { Opened(frame.Gate) }), wear = Worn(pins, hairs, pitch) }
            : default;
    }

    private static unsafe Film_wear Worn(PinnedMemory pins, Seq<FilmWear> wear, float pitch) {
        Film_marks[] marks = Marks(wear, pitch);
        return new() { marks = pins.Of<Film_marks>(marks), mark_count = (nuint)marks.Length };
    }
}

public static class FilmExposures {
    extension(FilmProcess process) {
        [Description("Light of a spectral render as the layers of this film record it. Each slice of the texture holds one wavelength, and light the layers recorded before can be added. Develop it as a photograph whose exposure is FilmExposureSource.IntegratedLayers")]
        public Fin<Picture> Exposed(FilmCapture capture, IGpuResource slices, Option<Picture> before = default)
            => process.Table(Gamut.StandardRgb).Map(table => new KernelRun(KernelRecord.Kernel(new Film_exposure {
                light = capture.Holding.Map(reflectance: film_light_code.reflectance, radiance: film_light_code.radiance),
                shortest = (float)capture.Shortest.Micrometers, interval = (float)capture.Interval.Micrometers, flicker = capture.Flicker,
            }, ShaderFunction.ImagingFilmExposure) with {
                Reads = [KernelResource.Unbound, Picture.Of(slices, new PixelContent.Values()), KernelResource.Of(before), table],
            }, new KernelOutput.Picture()).Picture());
    }
}

internal static class Burns {
    internal static IO<Unit> Burned(Target target, ImageFilter.Burned pass) {
        double seconds = pass.Time.TotalSeconds;
        Film_gauge gauge = pass.Burn.Gauge.Parameters();
        imaging_film_stop stop = pass.Burn.Stop.Parameters();
        Film_frame shown = FilmTypes.film_frame_shown(gauge, (uint)target.Extent.Width, (uint)target.Extent.Height, seconds - FilmTypes.imaging_film_stood(stop, seconds));
        return target.Scope.Record(nameof(Planners.imaging_film_burn_plan), _ => new Imaging_film_burning {
            seconds = seconds, burn = pass.Burn.Parameters(), stop = stop, frame = shown with { reel = unchecked((uint)pass.Strip.Seed) ^ pass.Strip.Stream },
            stopped = FilmTypes.film_frame_index(gauge, stop.start),
        }, target.Extent, ((uint)Imaging_film_burn_role.transmitted, target.Destination), [((uint)Imaging_film_burn_role.picture, Some(target.Source))]);
    }
}
