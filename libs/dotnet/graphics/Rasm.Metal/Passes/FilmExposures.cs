using System.ComponentModel;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Film;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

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
