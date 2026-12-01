using System.Collections.Generic;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Calibration;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Metal.Encoding;

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class PassGraph(Func<ImageSource, UInt128> content) {
    private readonly Dictionary<PixelPass, UInt128> digests = new(ReferenceEqualityComparer.Instance);
    private readonly Dictionary<UInt128, Lowered> lowered = new();

    internal UInt128 Digest(PixelPass pass) {
        if (digests.TryGetValue(pass, out UInt128 known))
            return known;
        PixelPass resolved = Plan.Resolved(pass);
        UInt128 digest = ReferenceEquals(resolved, pass) ? Lower(pass) : Digest(resolved);
        digests[pass] = digest;
        return digest;
    }

    internal Lowered Found(UInt128 digest) => lowered[digest];

    private UInt128 Lower(PixelPass pass) {
        Work work = Plan.Lowering(pass);
        Seq<UInt128> edges = (pass.Inputs + Plan.Created(work)).Map(Digest).Distinct().Strict();
        UInt128 digest = work.Digest(Digest, content);
        lowered.TryAdd(digest, new Lowered(digest, work, edges, Plan.Constant(work, edges.Map(edge => lowered[edge].Constant))));
        return digest;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Digests {
    extension(Work work) {
        internal UInt128 Digest(Func<PixelPass, UInt128> pass, Func<ImageSource, UInt128> content) {
            XxHash128 digest = new XxHash128().Integer(KernelCodes.Code<Work>(work));
            work.Switch((Digest: digest, Pass: pass, Content: content),
                frame: static (_, _) => unit,
                guide: static (state, guide) => ignore(state.Digest.Integer(KernelCodes.Ordinal(GuideRole.Items, guide.Role))),
                image: static (state, image) => ignore(state.Digest.Integer(state.Content(image.Source))),
                data: static (state, data) => ignore(state.Digest.Integer(state.Content(data.Source))),
                cached: static (_, _) => unit,
                program: static (state, program) => ignore(program.Steps.Fold(state.Digest.Integer(state.Pass(program.Source)), (hash, step) => hash.Call(step, state.Pass))),
                library: static (state, library) => ignore(library.Textures.Fold(state.Digest.Call(library.Kernel, state.Pass), (hash, texture) => hash.Integer(state.Pass(texture))).Extent(library.Extent)),
                product: static (state, product) => ignore(product.Pass.Arguments.Fold(
                    state.Digest.Text(product.Pass.Function.Library.FullName ?? string.Empty).Text(product.Pass.Function.Entry).Bytes(product.Pass.Function.Parameters.Span).Extent(Some(product.Pass.Extent)),
                    (hash, argument) => hash.Integer(state.Pass(argument)))),
                filtered: static (state, filtered) => ignore(state.Digest.Integer(state.Pass(filtered.Pass.Input)).Terms(Parameters.Filter(filtered.Pass.Filter), state.Pass)),
                measured: static (state, measured) => ignore(state.Digest.Integer(state.Pass(measured.Pass.Input)).Terms(Parameters.Measurement(measured.Pass.Measurement), state.Pass)),
                convolved: static (state, convolved) => ignore(state.Digest.Integer(state.Pass(convolved.Pass.Input)).Integer(state.Pass(convolved.Pass.Spread)).Integer(KernelCodes.Ordinal(WrapMode.Items, convolved.Pass.Border))),
                spectrum: static (state, spectrum) => ignore(state.Digest.Extent(Some(spectrum.Pass.Extent)).Terms(Parameters.Field(spectrum.Pass.Field), state.Pass)),
                sorted: static (state, sorted) => ignore(state.Digest.Integer(state.Pass(sorted.Pass.Input)).Terms(Parameters.Order(sorted.Pass.Order), state.Pass)),
                palettized: static (state, palettized) => ignore(state.Digest.Integer(state.Pass(palettized.Input)).Terms(Parameters.Palette(palettized.Palette), state.Pass)),
                glyphs: static (state, glyphs) => ignore(state.Digest.Extent(Some(glyphs.Extent)).Terms(Parameters.Field(glyphs.Field), state.Pass)),
                denoised: static (state, denoised) => ignore(state.Digest.Integer(state.Pass(denoised.Pass.Color)).Terms(Parameters.Denoised(denoised.Pass), state.Pass)));
            return digest.GetCurrentHashAsUInt128();
        }
    }

    extension(XxHash128 digest) {
        private XxHash128 Call(Call call, Func<PixelPass, UInt128> pass) => digest.Text(call.Function).Terms(call.Terms, pass);

        private XxHash128 Terms(Terms terms, Func<PixelPass, UInt128> pass) =>
            terms.Bindings.Fold(
                digest.Bytes(terms.Bytes.AsSpan()),
                (hash, binding) => hash.Integer(binding.Offset).Integer(KernelCodes.Code<Table>(binding.Source)).Integer(binding.Source.Switch(
                    pass,
                    pass: static (digested, held) => digested(held.Source),
                    texels: static (_, texels) => Textures.Digest(texels),
                    lattice: static (_, lattice) => Textures.Digest(lattice),
                    curve: static (_, curve) => Textures.Digest(curve))));

        private XxHash128 Extent(Option<PixelExtent> extent) => extent.Match(Some: held => digest.Integer(held.Width).Integer(held.Height), None: () => digest.Flag(false));
    }
}

internal static class Parameters {

    // --- [FILTERS]

    internal static Terms Filter(ImageFilter filter) =>
        filter.Switch(Terms.Empty.Case(filter),
            gaussian: static (terms, gaussian) => gaussian switch { (var sigma, var border) => terms.Double(sigma).Choice(WrapMode.Items, border) },
            separable: static (terms, separable) => separable switch { (var row, var column, var border) => terms.Values(row.AsSpan()).Values(column.AsSpan()).Choice(WrapMode.Items, border) },
            convolution: static (terms, convolution) => convolution switch {
                (var width, var height, var weights, var border) => terms.Signed(width).Signed(height).Values(weights.AsSpan()).Choice(WrapMode.Items, border),
            },
            box: static (terms, box) => box switch { (var width, var height) => terms.Signed(width).Signed(height) },
            integral: static (terms, integral) => integral switch { ImageFilter.Integral(var squares) => terms.Flag(squares) },
            laplacian: static (terms, _) => terms,
            dilate: static (terms, dilate) => dilate switch { (var width, var height, var probe) => terms.Signed(width).Signed(height).Values(probe.AsSpan()) },
            scale: static (terms, scale) => scale switch { (var extent, var sampling) => terms.Extent(extent).Choice(Sampling.Items, sampling) },
            transpose: static (terms, _) => terms,
            distanceTransform: static (terms, _) => terms,
            cumulativeSum: static (terms, sum) => sum switch { (var axis, var exclusive) => terms.Signed(axis).Flag(exclusive) },
            normalScores: static (terms, _) => terms,
            bloom: static (terms, bloom) => bloom switch { ImageFilter.Bloom(var levels) => terms.Signed(levels) },
            ghosts: static (terms, ghosts) => ghosts switch { (var sigma, var iterations, var modulation) => terms.Scalar(sigma).Signed(iterations).Scalar(modulation) },
            bokehGather: static (terms, gather) => gather switch {
                (var iris, var fringe, var radius, var smoothing) => terms.Iris(iris).Double(fringe).Texture(new Table.Pass(radius)).Double(smoothing),
            },
            localTone: static (terms, tone) => tone switch {
                (var highlights, var shadows, var detail, var cell, var surround, var working) =>
                    terms.Scalar(highlights).Scalar(shadows).Scalar(detail).Double(cell).Double(surround).Matrix(working.ToXyz),
            },
            kuwaharaQuadrants: static (terms, kuwahara) => kuwahara switch { ImageFilter.KuwaharaQuadrants(var radius) => terms.Double(radius) },
            kuwaharaSectors: static (terms, kuwahara) => kuwahara switch {
                (var radius, var uniformity, var sharpness, var eccentricity) => terms.Double(radius).Double(uniformity).Scalar(sharpness).Scalar(eccentricity),
            },
            edgeResponse: static (terms, response) => response switch { ImageFilter.EdgeResponse(var @operator) => terms.Choice(EdgeOperator.Items, @operator) },
            lines: static (terms, lines) => lines switch {
                (var threshold, var width, var line, var under, var floor) => terms.Scalar(threshold).Scalar(width).Light(line).Light(under).Scalar(floor),
            },
            outlines: static (terms, outlines) => outlines switch {
                (var depth, var strokes, var paper, var mode) => strokes.Fold(terms.Texture(new Table.Pass(depth)).Choice(BlendingMode.Items, mode).Flag(paper.IsSome), static (written, stroke) => written.Stroke(stroke))
                    .Light(paper),
            });

    // --- [MEASUREMENTS]

    internal static Terms Measurement(Measurement measurement) =>
        measurement.Switch(Terms.Empty.Case(measurement),
            luminance: static (terms, luminance) => luminance switch { (var statistic, var working) => terms.Choice(FrameStatistic.Items, statistic).Matrix(working.ToXyz) },
            percentiles: static (terms, percentiles) => percentiles switch {
                (var low, var high, var working) => terms.Scalar(low).Scalar(high).Flag(working.IsSome).Matrix(working.Map(static gamut => gamut.ToXyz).IfNone(Matrix4x4.Identity)),
            },
            metering: static (terms, metering) => metering switch {
                ((var low, var high, var center, var start, var end), var working) => terms.Scalar(low).Scalar(high).Scalar(center).Pair(start).Pair(end).Matrix(working.ToXyz),
            },
            scope: static (terms, scope) => scope switch { Pixels.Measurement.Scope(var kind) => Scope(terms, kind) },
            clipping: static (terms, clipping) => clipping switch { Pixels.Measurement.Clipping(var levels) => levels switch { (var low, var high) => terms.Scalar(low).Scalar(high) } },
            range: static (terms, range) => range switch { Pixels.Measurement.Range(var working) => terms.Matrix(working.ToXyz) },
            palette: static (terms, palette) => palette switch { (var size, var region) => terms.Signed(size).Rectangle(region) },
            lighting: static (terms, lighting) => lighting switch { (var working, var analysis, var size) => terms.Matrix(working.ToXyz).Extent(analysis).Signed(size) },
            patches: static (terms, patches) => patches switch { (var placement, var working) => terms.Placement(placement).Matrix(working.ToXyz) },
            comparison: static (terms, comparison) => comparison switch { Pixels.Measurement.Comparison(var reference) => terms.Texture(new Table.Pass(reference)) },
            temperature: static (terms, temperature) => temperature switch { (var working, var region) => terms.Matrix(working.ToXyz).Rectangle(region) });

    private static Terms Scope(Terms terms, Scope scope) =>
        scope.Switch(terms.Case(scope),
            histogram: static (written, histogram) => histogram switch { (var bins, var top, var working) => written.Signed(bins).Signed(top).Matrix(working.ToXyz) },
            waveform: static (written, waveform) => waveform switch { (var plot, var working) => written.Extent(plot).Matrix(working.ToXyz) },
            vectorscope: static (written, vectorscope) => vectorscope switch { (var plot, var encoding, var magnification) => written.Extent(plot).Matrix(encoding).Scalar(magnification) },
            chromaticity: static (written, chromaticity) => chromaticity switch { (var plot, var matrix, var encoding) => written.Extent(plot).Matrix(matrix).Case(encoding).Transferred(encoding) });

    // --- [SORTING]

    internal static Terms Order(SortOrder order) =>
        order.Switch(Terms.Empty.Case(order),
            spans: static (terms, spans) => spans switch {
                (var metric, var direction, var style, var working, var low, var high) =>
                    terms.Choice(SortMetric.Items, metric).Choice(SortDirection.Items, direction).Styled(style).Matrix(working.ToXyz).Scalar(low).Scalar(high),
            },
            keyed: static (terms, keyed) => keyed switch { (var channel, var descending) => terms.Signed(channel).Flag(descending) });

    // --- [PALETTES]

    internal static Terms Palette(QuantizationScheme.Palette palette) =>
        palette switch {
            (var source, var method, var strength) => source.Switch(Terms.Empty.Case(source).Choice(Dither.Items, method).Scalar(strength),
                reduced: static (terms, reduced) => reduced switch { PaletteSource.Reduced(var colors) => terms.Flag(colors.IsSome).Signed(colors.IfNone(0)) },
                mapped: static (terms, mapped) => mapped switch { PaletteSource.Mapped(var lights) => terms.Texture(new Table.Pass(lights)) }),
        };

    // --- [FIELDS]

    internal static Terms Field(ProceduralField field) =>
        field.Switch(Terms.Empty.Case(field),
            normals: static (terms, _) => terms,
            tiled: static (terms, _) => terms,
            spectral: static (terms, spectral) => spectral switch { (var exponent, var scale, var density, var seed) => terms.Double(exponent).Double(scale).Double(density).Seeded(seed) },
            distance: static (terms, _) => terms,
            coverage: static (terms, _) => terms,
            focus: static (terms, _) => terms,
            spread: static (terms, spread) => spread.Function.Switch(terms,
                veiling: static (written, _) => written,
                diffraction: static (written, diffraction) => diffraction switch { (var pupil, var airy, var working) => written.Iris(pupil).Double(airy).Matrix(working.ToXyz) },
                bokeh: static (written, _) => written),
            surface: static (terms, _) => terms,
            glyphs: static (terms, glyphs) => terms.Text(glyphs.Characters).Choice(GlyphFont.Items, glyphs.Font).Double(glyphs.Cell),
            noise: static (terms, _) => terms);

    // --- [DENOISING]

    internal static Terms Denoised(PixelPass.Denoised denoised) =>
        denoised switch {
            (_, var guides, var filter, var quality) => guides.Match(
                Some: held => held switch {
                    (var albedo, var normal, var clean) => Terms.Empty.Flag(true).Texture(new Table.Pass(albedo)).Flag(normal.IsSome).Texture(normal.Map(static pass => (Table)new Table.Pass(pass))).Flag(clean),
                },
                None: static () => Terms.Empty.Flag(false)) switch {
                    var terms => filter.Switch(terms.Signed((int)quality).Case(filter),
                        beauty: static (written, _) => written,
                        lightmap: static (written, lightmap) => lightmap switch { DenoiseFilter.Lightmap(var directional) => written.Flag(directional) },
                        albedo: static (written, _) => written,
                        normal: static (written, _) => written),
                },
        };

    // --- [WRITERS]

    extension(Terms terms) {
        private Terms Case<TUnion>(TUnion value) where TUnion : class => terms.Count(KernelCodes.Code(value));

        private Terms Choice<T>(IReadOnlyList<T> items, T item) where T : class => terms.Count(KernelCodes.Ordinal(items, item));

        private Terms Extent(PixelExtent extent) => terms.Signed(extent.Width).Signed(extent.Height);

        private Terms Rectangle(Option<Rectangle> region) =>
            terms.Flag(region.IsSome) switch {
                var flagged => region.Map(held => flagged.Signed(held.X).Signed(held.Y).Signed(held.Width).Signed(held.Height)).IfNone(flagged),
            };

        private Terms Text(string text) => terms.Values(text.AsSpan());

        private Terms Light(SignalLight light) => terms.Texture(new Table.Pass(Calls.Lit(light))).Scalar(light.Linear.W);

        private Terms Light(Option<SignalLight> light) => light.Map(terms.Light).IfNone(terms);

        private Terms Stroke(ContourLine stroke) =>
            stroke switch {
                (var sources, var alignment, var width, var color) => sources.Fold(terms.Scalar(alignment).Light(color).Width(width).Count((uint)sources.Count), static (written, source) => written.Mark(source.Marks, source.Guide)),
            };

        private Terms Mark(ContourMarks marks, PixelPass guide) =>
            marks.Switch(terms.Case(marks).Texture(new Table.Pass(guide)),
                identity: static (written, _) => written,
                silhouette: static (written, silhouette) => silhouette switch { (var lens, var step) => written.Projected(lens).Double(step) },
                crease: static (written, crease) => crease switch { ContourMarks.Crease(var angle) => written.Double(angle) });

        private Terms Width(ContourWidth width) =>
            width switch {
                (var pixels, var world, var taper) => terms.Double(pixels).World(world) switch {
                    var written => taper.Match(
                        Some: held => written.Flag(true).Double(held.Near).Texture(new Table.Pass(held.Taper)),
                        None: () => written.Flag(false)),
                },
            };

        private Terms Placement(ChartPlacement placement) =>
            placement.Switch(terms.Case(placement).Chart(placement.Chart).Quad(placement.Quad).Scalar(placement.Footprint),
                flat: static (written, _) => written,
                latLong: static (written, latLong) => written.Scalar((float)latLong.View.Heading.Radians.ToDouble()).Scalar((float)latLong.View.Elevation.Radians.ToDouble())
                    .Scalar((float)latLong.View.Roll.Radians.ToDouble()).Projected(latLong.Lens));

        private Terms Chart(ColorChart chart) =>
            chart.D50.Fold(terms.Signed(chart.Columns).Signed(chart.Neutral).Count((uint)chart.D50.Count), static (written, patch) => written.Vector(patch));

        private Terms World(Option<(double Meters, Camera Camera)> world) =>
            world.Match(
                Some: held => terms.Flag(true).Double(held.Meters).Camera(held.Camera),
                None: () => terms.Flag(false));

        private Terms Quad(FrameQuad quad) => terms.Pair(quad.TopLeft).Pair(quad.TopRight).Pair(quad.BottomRight).Pair(quad.BottomLeft);
    }
}
