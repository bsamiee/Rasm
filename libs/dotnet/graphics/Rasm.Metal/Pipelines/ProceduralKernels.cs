using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Video;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;
using Rasm.Metal.Textures;
using Rasm.Metal.Vectors;
using Wacton.Unicolour;
using static Rasm.Metal.Pictures.KernelRecord;
using static Rasm.Metal.Pipelines.PixelKernels;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ProceduralKernels {
    private const float TriangleHeight = 0.8660254f;

    private static readonly PixelExtent s_rampBins = PixelExtent.Validated(64, 64).ThrowIfFail();
    private static readonly PixelExtent s_rampBlocks = PixelExtent.Validated(8, 8).ThrowIfFail();
    private static readonly (shading_ornament_design Design, Seq<(int Offset, KernelRows.Stated Rows)> Lists) s_hexagons
        = Celled(new Vector2(1.5f, TriangleHeight), new Vector2(0f, 2f * TriangleHeight), Even(6, Vector2.Zero, 0d));
    private static readonly (shading_ornament_design Design, Seq<(int Offset, KernelRows.Stated Rows)> Lists) s_triangles
        = Celled(Vector2.UnitX, new Vector2(0.5f, TriangleHeight), Even(3, new Vector2(0.5f, TriangleHeight / 3f), 7d / 6d), Even(3, new Vector2(1f, TriangleHeight * 2f / 3f), 1d / 6d));

    // --- [FIELDS]

    internal static Fin<Work> Generated(Picture.Generated generated)
        => (generated.Field switch {
            ProceduralField.DepthVeil veil => new Work.Kernel(KernelRecord.Of(new Depth_veil { density = veil.Density }).Called(ShaderFunction.ImagingDepthVeil), [veil.Distances]),
            Reprojection projected => Reprojections.Encode(projected, generated.Extent),
            Finishing finishing => Restoration.Encode(finishing, generated.Extent),
            Drafting drawing => Surfaces.Encode(drawing, generated.Extent),
            ProceduralField.SkyView sky => Atmospheres.Encode(sky, generated.Extent),
            ProceduralField.Fog fog => Atmospheres.Encode(fog, generated.Extent),
            ProceduralField.Volumes volumes => LitVolumes.Encode(volumes, generated.Extent),
            ProceduralField.PaintedFlame flame => LitVolumes.Encode(flame),
            ProceduralField.Weather weather => Storms.Encode(weather, generated.Extent),
            ProceduralField.WetPane pane => Storms.Encode(pane, generated.Extent),
            ProceduralField.GroundWeather ground => Grounds.Encode(ground, generated.Extent),
            ProceduralField.Sea sea => Waters.Encode(sea, generated.Extent),
            ProceduralField.Slice slice => Atmospheres.Encode(slice, generated.Extent),
            Shading shade => Surfaces.Encode(shade, generated.Extent),
            Matching match => ColorMatching.Encode(match, generated.Extent),
            Printing print => Impressions.Encode(print, generated.Extent),
            Tiling tiles => Tilings.Encode(tiles, generated.Extent),
            DrawnVectors drawn => VectorPicture.Lowered(drawn),
            ProceduralField.Starfield stars => Starfields.Encode(stars, generated.Extent),
            ProceduralField.FilmTable film => Films.Table(film, generated.Extent),
            ProceduralField.ScatterSites sites => Work.Draw((sites, generated.Extent), generated.Extent, Populations.Relaxed),
            ProceduralField.PopulationLayer population => Populations.Encode(population, generated.Extent),
            ProceduralField.SkyProfile profile => Skies.Encode(profile, generated.Extent),
            ProceduralField.SkyKey sky => Skies.Encode(sky, generated.Extent),
            ProceduralField.Peaks peaks => new Work.Kernel(
                KernelRecord.Of(new Peak_key { light = new Light_weights { rgb = peaks.Working.Luminance }, stops = peaks.Stops, within = peaks.Within }).Called(ShaderFunction.ImagingPeakKey),
                [peaks.Input, peaks.Finest, peaks.Fine, peaks.Coarse, peaks.Coarsest, peaks.Brightest]),
            ProceduralField.DepthMeters depth => new Work.FusedChain(depth.Distances, [KernelRecord.Of(new shading_camera_depth { scale = depth.Meters }).Called(ShaderFunction.ImagingDepth)]),
            ProceduralField.UnitNormals normals => new Work.FusedChain(normals.Sums, [new KernelRecord(ShaderFunction.ImagingNormals)]),
            ProceduralField.ReferencePicture { Lighting: var lighting } =>
                from table in Picture.Table([.. lighting.Highlights.Bind(static lamp => Seq(
                    new Vector4(lamp.CenterAcross, lamp.CenterUp, lamp.Sharpness, lamp.Intensity), new Vector4(lamp.Gel.Light, 0f))), Vector4.Zero])
                select (Work)new Work.Kernel(Lit(lighting), [table]),
            ProceduralField.Flare flare => Work.Draw(flare, generated.Extent, Flares.Drawn),
            ProceduralField.Normals normals => new Work.Kernel(NormalDispatch(normals)),
            ProceduralField.Tiled tiled => new Work.Kernel(KernelRecord.Of(bind => new metal_tiled_parameters {
                tile = bind(tiled.Tile), frame = tiled.Frame, has_seed = tiled.Seed.IsSome.Flag,
                seed = tiled.Seed.Map(static seed => seed.Parameters()).IfNone(new metal_seed_parameters()),
            }).Called(ShaderFunction.Tiled)),
            ProceduralField.NoiseMask mask => Work.Draw(mask, generated.Extent, static (scope, held, destination) =>
                scope.Record(nameof(Planners.imaging_noise_mask_plan), _ => new imaging_noise_mask {
                    domain = held.Domain, frames = (uint)held.Frames, seed = held.Seed, spread = held.Deviation, persistence = held.Persistence,
                }, (imaging_noise_mask_role.mask, destination))),
            ProceduralField.Patches patches => Selections.Patched(patches, generated.Extent),
            ProceduralField.Distance distance => Interpreted(distance.Field, distance.Frame, static header => KernelRecord.Of(header).Called(ShaderFunction.Distance)),
            ProceduralField.Focus focus => Interpreted(focus.Region, focus.Frame, header =>
                KernelRecord.Of(new metal_focus_parameters { program = header, feather = focus.Feather, power = focus.Power, cap = focus.Cap }).Called(ShaderFunction.Focus)),
            ProceduralField.Spread spread => Work.Draw(spread, generated.Extent, Lenses.Spread),
            ProceduralField.Noise noise => Selections.Shown(noise, generated.Extent),
            ProceduralField.STMap => Fault.Of(ImagingReason.Unsupported, nameof(ProceduralField.STMap)),
            ProceduralField.DensityLayer layer => Formed(layer, generated.Extent),
            ProceduralField.RampGradient gradient => Dispatch(
                new Ramp_gradient {
                    frame = gradient.Frame, extent = gradient.Extent, kind = gradient.Kind.Map(linear: Gradient_kind_code.linear, radial: Gradient_kind_code.radial,
                        angular: Gradient_kind_code.angular, box: Gradient_kind_code.box),
                },
                Summed(gradient.Colors, gradient.Encoding, WaveProfile.Saw)),
            ProceduralField.Stripes stripes => Striped(stripes),
            ProceduralField.CornerColors corners => new Work.Kernel(
                KernelRecord.Of(corners.Ease).Called(ShaderFunction.CornerColors), [ColorKernels.Table(corners.Encoding, corners.TopLeft, corners.TopRight, corners.BottomRight, corners.BottomLeft)]),
            ProceduralField.ColorFieldLayer field => Dispatch(new Color_field_layer {
                falloff = field.Falloff, grain = field.Grain,
                hue = field.Hue, seed = field.Seed.Parameters(),
            }, [field.Points]),
            ProceduralField.Grid layer => Ruled(layer, generated.Extent),
            ProceduralField.ShapeLayer shape => Dispatch(shape.Style.Parameters(shape.Frame, shape.Seed, shape.Band),
                [shape.Distances, ColorKernels.Table(shape.Encoding, shape.Style.Outline.Cons(shape.Style.Fill.ToSeq()))]),
            ProceduralField.Bolt bolt => Bolts.Encode(bolt, generated.Extent),
            ProceduralField.DamagedSignal signal => Videos.Damaged(signal, generated.Extent),
            PlayedFrame played => Videos.Played(played, generated.Extent),
        })
        .Map(work => work is Work.Kernel kernel ? kernel with { Extent = Some(generated.Extent) } : work);

    internal static KernelRecord NormalDispatch(ProceduralField.Normals normals)
        => KernelRecord.Of(new metal_normals_parameters {
            seed = normals.Seed.Parameters(),
            has_lines = normals.Lines.IsSome.Flag, lines = normals.Lines.IfNone(0),
        }).Called(ShaderFunction.Normals);

    private static Work Formed(ProceduralField.DensityLayer layer, PixelExtent extent) {
        VortexField vortex = layer.Vortex.IfNone(static () => VortexField.Default with { Radius = ShortSideLength.Create(0f) });
        imaging_density_picture picture = new() {
            paint = new imaging_density_transfer {
                extinction = new Vector3(layer.Extinction.IfNone(-1f)), absorbed = 1f, toward = new Vector3(layer.Lighting, 0f), shadow = layer.Shadow,
                lit = layer.Lit, risen = layer.Risen, level = layer.Level,
            },
            cover = 1f,
            matter = new imaging_noise_density {
                noise = layer.Source.At(layer.Time, layer.Seed), bend = layer.Bend.At(layer.Time, layer.Seed), bend_reach = layer.Warp,
                vortex_radius = vortex.Radius, vortex_twist = (float)vortex.Twist.Revolutions, vortex_tunnel = vortex.Tunnel, vortex_turns = vortex.Turns(layer.Time),
                vortex_arms = (uint)vortex.Arms,
                envelope = layer.Envelope.Map(static envelope => new Vector3(Vector2.One / new Vector2(envelope.Width, envelope.Height), 0f)).IfNone(Vector3.Zero),
                contrast = layer.Contrast, bank = layer.Bank,
            },
            frame = layer.Frame,
        };
        return Work.Draw((
            Picture: picture, Colors: ColorKernels.Table(layer.Colors.Samples.AsSpan(), layer.Encoding.Transfer),
            Glow: layer.Glow.Map(ramp => ColorKernels.Table(ramp.Samples.AsSpan(), layer.Encoding.Transfer))), extent, static (scope, held, shown) =>
                scope.Record(nameof(Planners.imaging_density_plan), _ => new imaging_density { picture = held.Picture }, (imaging_density_role.shown, shown),
                    [(imaging_density_role.colors, held.Colors), (imaging_density_role.glow, held.Glow)]));
    }

    // --- [GRIDS]

    private static Fin<Work> Ruled(ProceduralField.Grid layer, PixelExtent extent) {
        const float Unseen = 0.1f;
        float side = 1f / new Vector2(layer.Frame.M11, layer.Frame.M12).Length();
        float width = layer.Band * side;
        float deviation = float.Sqrt(float.Max(width * width - 1f, 0f) / 12f);
        Seq<FieldNode<Picture>> fields = Coursed(layer, side);
        return deviation > Unseen ? Softened(layer, extent, deviation)
            : new FieldGraph<Picture>(fields) { Results = [(uint)fields.Count] }.Lowered().Map(chain => Work.Draw(chain, extent, Shown));

        static unsafe IO<Unit> Shown(CommandScope scope, FieldChain<Picture> chain, MPSImage shown)
            => scope.Record(nameof(Planners.imaging_field_plan), pins => new imaging_field_picture { holds = field_texel.lanes, fields = pins.Of(chain.Bytes) }, (imaging_field_role.picture, shown),
                chain.Pictures.Map(static (picture, index) => (imaging_field_role.followed + (uint)index, new PlannedSource(picture))));
    }

    [Description("The same grid through an edge wider than a pixel, drawn past its sides so that the blur meets nothing but the grid there")]
    private static Fin<Work> Softened(ProceduralField.Grid layer, PixelExtent extent, float deviation) {
        int margin = int.Min((int)float.Ceiling(4f * deviation), (TexturePool.MaximumExtent - int.Max(extent.Width, extent.Height)) / 2);
        return PixelExtent.Validated(extent.Width + 2 * margin, extent.Height + 2 * margin).Map(whole => Filtering.Plan(new Picture.Filtered(
            new Picture.Filtered(new Picture.Generated(whole, layer with { Band = 0f, Frame = Matrix3x2.CreateTranslation(-margin, -margin) * layer.Frame }), new ImageFilter.Gaussian(deviation, WrapMode.Clamp)),
            new ImageFilter.Crop(new(margin, margin, extent.Width, extent.Height)))));
    }

    private static Seq<FieldNode<Picture>> Coursed(ProceduralField.Grid layer, float side) {
        Grid grid = layer.Settings;
        float cell = grid.Cell;
        bool dotted = grid.Pattern == GridPattern.Dots;
        bool alternating = grid.Pattern == GridPattern.Checker;
        (shading_ornament_design Design, Seq<(int Offset, KernelRows.Stated Rows)> Lists) rows = (new() {
            courses = new shading_ornament_courses {
                length = (float)grid.Aspect, offset = grid.Offset, offset_every = uint.CreateSaturating(grid.OffsetPeriod),
                squash = (float)grid.Squash, squash_every = uint.CreateSaturating(grid.SquashPeriod), alternating = alternating.Flag,
            },
        }, []);
        (shading_ornament_design design, Seq<(int Offset, KernelRows.Stated Rows)> lists) = grid.Pattern.Map(
            lines: rows, checker: rows, brick: rows, dots: rows, hexagon: s_hexagons, triangle: s_triangles);
        Vector2 origin = Matrix3x2.Invert(layer.Frame, out Matrix3x2 pixels) ? pixels.Translation : Vector2.Zero;
        field_ornament ornament = new() {
            design = design with { form = dotted ? shading_ornament_form.drawn : shading_ornament_form.sides },
            strap = new shading_ornament_strap { width = (dotted ? 2f : 1f) * grid.LineWidth.Share / cell, crown = 1f, seed = layer.Seed.Hashed },
            place = new field_placement { basis = field_basis.site, origin = new Vector3(origin, 0f), turn = new Vector3(float.Atan2(layer.Frame.M12, layer.Frame.M11), 0f, 0f) },
            size = cell * side,
        };
        return dotted || grid.Pattern == GridPattern.Lines ? [Ink(grid.LineColor), Read(shading_ornament_reading.strap), Joined(field_operation.product, 1u, 2u, second: field_lane.x)] : [
            Ink(grid.CellColor), Ink(grid.AlternateColor), Read(shading_ornament_reading.piece),
            Joined(field_operation.over, 1u, 2u, mask: 3u, within: alternating ? field_lane.y : field_lane.z, share: alternating ? 1f : (float)grid.ColorSpread),
            Ink(grid.LineColor), Read(shading_ornament_reading.strap), Joined(field_operation.over, 4u, 5u, mask: 6u),
        ];

        FieldNode<Picture> Ink(Unicolour color) => FieldNode<Picture>.Over(
            Some<Picture>(new Picture.Positional(ColorKernels.Table(layer.Encoding, color), new PositionalOperation.Alpha(AlphaConvention.Associated))), field_sampling.nearest, field_basis.frame);

        FieldNode<Picture> Read(shading_ornament_reading reading) => FieldNode<Picture>.Of(field_kind.ornament, ornament with { reading = reading }) with { Lists = lists };

        static FieldNode<Picture> Joined(
            field_operation operation, uint from, uint to, uint mask = 0u, field_lane second = field_lane.each, field_lane within = field_lane.x, float share = 1f)
            => FieldNode<Picture>.Of(field_kind.combination, new field_combination {
                operation = operation, first = from, first_lane = field_lane.each, second = to, second_lane = second, mask = mask, mask_lane = within, share = share,
            });
    }

    [Description("A design of cells that repeat after two steps, each of a kind of its own, in lengths of their side")]
    private static (shading_ornament_design Design, Seq<(int Offset, KernelRows.Stated Rows)> Lists) Celled(Vector2 along, Vector2 up, params Seq<Seq<shading_ornament_corner>> cells)
        => (new() { along = along, up = up }, [
            Listed(nameof(shading_ornament_design.corners), cells.Flatten()),
            Listed(nameof(shading_ornament_design.tiles), cells.Map(static (cell, kind) => new shading_ornament_tile { corners = (uint)cell.Count, kind = (uint)kind })),
        ]);

    private static (int Offset, KernelRows.Stated Rows) Listed<T>(string member, Seq<T> rows) where T : unmanaged
        => ((int)Marshal.OffsetOf<field_ornament>(nameof(field_ornament.design)) + (int)Marshal.OffsetOf<shading_ornament_design>(member), (KernelRows.Stated)KernelRows.Of<T>([.. rows]));

    private static Seq<shading_ornament_corner> Even(int sides, Vector2 middle, double first)
        => toSeq(Range(0, sides)).Map(corner => {
            (double sine, double cosine) = double.SinCosPi(first + 2d * corner / sides);
            return new shading_ornament_corner { place = middle + new Vector2((float)cosine, (float)sine) * (float)(0.5d / double.SinPi(1d / sides)) };
        }).Strict();

    // --- [LAYERS]

    [Description("A setup as its kernel takes it, whose lamps stand in a table beside it")]
    private static KernelRecord Lit(ReferenceLighting lighting) {
        using PinnedMemory pins = new();
        return KernelRecord.Of(lighting.Parameters(Gamut.StandardRgb, pins) with { highlights = default }).Called(ShaderFunction.ImagingReferencePicture);
    }

    private static Work.Kernel Striped(ProceduralField.Stripes stripes) {
        (double sine, double cosine) = double.SinCos(stripes.Bend.Radians);
        return Dispatch(
            new Stripe_layer {
                frame = stripes.Frame, bend = new Vector2((float)cosine, (float)sine), wavelength = stripes.Wavelength, start = stripes.Start, radial = stripes.Radial,
            },
            Summed(stripes.Colors, stripes.Encoding, stripes.Profile, stripes.Duty));
    }

    private static Seq<KernelSource> Summed(RampTable ramp, ColorEncoding encoding, WaveProfile profile, float duty = 0.5f) {
        Picture bins = PixelKernel.Of(new Ramp_bins { profile = (metal_wave_profile_code)profile, offset = ramp.Offset, duty = duty }).Drawn(s_rampBins, [ColorKernels.Table(ramp.Samples.AsSpan(), encoding.Transfer)]);
        Picture within = new Picture.Filtered(bins, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: true));
        Picture totals = Kernel(ShaderFunction.RampTotals).Drawn(s_rampBlocks, bins, within);
        return [bins, within, totals, new Picture.Filtered(totals, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: false))];
    }

    private static Fin<Work> Interpreted(DistanceField region, Matrix3x2 frame, Func<metal_field_program_parameters, KernelRecord> record, params Seq<KernelSource> reads)
        => KernelRecord.Shaped(region, frame, record).Map(Work (program) => new Work.Kernel(program, reads));
}
