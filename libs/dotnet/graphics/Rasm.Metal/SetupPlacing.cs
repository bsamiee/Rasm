using System.ComponentModel;
using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using UnitsNet;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A setup where it stands in a scene. A white card that faces a lamp of 0 stops sends back a radiance of 1")]
public sealed record PlacedSetup(
    [property: Description("Each with the temperature of the body whose spectrum it has, none for a lamp known by its color")] Seq<(EffectLamp Lamp, Option<UnitsNet.Temperature> Body)> Lamps,
    Seq<LampMask> Cards,
    [property: Description("Sky and ground, or the room, with up as +z of the scene")] Studio Surroundings,
    [property: Description("Light on a white card that shows as 1")] Illuminance Illuminance);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SetupPlacing {
    private static readonly shading_light_daylight s_daylight = LightDaylight.Measured.Parameters();

    extension(LightingSetup setup) {
        [Description("The same light as lamps, cards and a sky alone. The sun of a clear day, the slope and the rim are lamps, each lamp states its own distance, none is mirrored, and the light it is exposed for is a number")]
        public unsafe LightingSetup Plain {
            get {
                using PinnedMemory pins = new();
                shading_light_rig* rig = pins.Of<shading_light_rig>(new[] { setup.Parameters(Gamut.StandardRgb, pins) });
                shading_light_daylight* daylight = pins.Of<shading_light_daylight>(new[] { s_daylight });
                return Standing(setup, ShadingTypes.shading_light_rig_exposed(rig, daylight).illuminance, ShadingTypes.shading_light_rig_sky(rig, daylight),
                    [.. toSeq(Range(0, setup.Lamps.Count + ShadingTypes.shading_light_rig_added_lamps)).Map(index => ShadingTypes.shading_light_rig_lamp_at(rig, daylight, (uint)index))],
                    setup.Mirrored ? setup.Cards.Map(static card => card with { Azimuth = -card.Azimuth }) : setup.Cards);
            }
        }

        [Description("Its lamps and cards in a scene. The rows of the stand are the directions to the right, up and toward the camera, each as long as the radius of the subject, and the middle of the subject, as those of the frame of a camera")]
        public unsafe PlacedSetup Placed(Matrix4x4 stand) {
            using PinnedMemory pins = new();
            shading_light[] lamps = new shading_light[setup.Lamps.Count + ShadingTypes.shading_light_rig_added_lamps];
            shading_lamp[] spectra = new shading_lamp[lamps.Length];
            shading_light_mask[] cards = new shading_light_mask[setup.Cards.Count];
            shading_light_rig_placed placed = NativeMethods.shading_rig_place(pins.Of<shading_light_rig>(new[] { setup.Parameters(Gamut.StandardRgb, pins) }), pins.Of<shading_light_daylight>(new[] { s_daylight }),
                stand, pins.Of<shading_light>(lamps), pins.Of<shading_lamp>(spectra), pins.Of<shading_light_mask>(cards));
            return new(
                toSeq(lamps.Take((int)placed.lamps)).Map(lamp => (EffectLamp.Of(lamp), lamp.emitter > 0u ? Some(UnitsNet.Temperature.FromKelvins(spectra[lamp.emitter - 1u].temperature)) : None)).Strict(),
                toSeq(cards).Map(LampMask.Of).Strict(), Studio.Of(placed.surroundings), Illuminance.FromLux(placed.illuminance));
        }

        [Description("The setup lit as a photograph is, for any renderer to measure")]
        public Reading<LightingSetup> Following(PixelFrame photograph, int most = 3) {
            Picture picture = Picture.Of(photograph, ColorEncoding.LinearSrgb);
            Picture small = new Picture.Filtered(picture, new ImageFilter.Scale(photograph.Size.Fitted(PixelExtent.Validated(256, 256).ThrowIfFail()), Resampling.Linear));
            return (picture.Read(new Measurement.Lighting()), small.Read(new Measurement.Palette(most))).Apply((light, palette) => setup.Following(light, palette, most)).As();
        }

        [Description("The setup with its key, fill and rim where the lights of a picture stood, in their colors and as bright beside each other, then a lamp for each color of the palette past the widest, up to as many as stated. "
            + "The setup says what no picture tells: which roles have a lamp, how wide each is and how far away. A picture whose light changes nowhere gives even light alone")]
        public unsafe LightingSetup Following(MeasuredLighting reading, Palette palette, int most = 3) {
            using PinnedMemory pins = new();
            imaging_light light = new() {
                direction = reading.Direction, key = reading.Key, fill = reading.Fill, ambient = reading.Ambient, rim = reading.Rim.IfNone(Vector3.Zero),
                ratio = reading.Ratio, backlight = reading.Backlight, steepest = reading.Steepest,
            };
            imaging_light_accent[] accents = [.. palette.Colors.Skip(1).Map(static entry => new imaging_light_accent {
                place = entry.Place.IfNone(new Vector2(0.5f)), color = Gamut.StandardRgb.Linear(entry.Color).AsVector3(),
            })];
            shading_light_rig_lamp[] lamps = new shading_light_rig_lamp[most];
            shading_light_rig_card[] cards = new shading_light_rig_card[setup.Cards.Count];
            shading_light_rig followed = NativeMethods.imaging_rig_follow(pins.Of<shading_light_rig>(new[] { setup.Parameters(Gamut.StandardRgb, pins) }), pins.Of<shading_light_daylight>(new[] { s_daylight }), &light,
                pins.Of<imaging_light_accent>(accents), (nuint)accents.Length, (uint)most, pins.Of<shading_light_rig_lamp>(lamps), pins.Of<shading_light_rig_card>(cards));
            return Standing(setup, followed.illuminance, followed.sky, lamps.AsSpan(0, (int)followed.lamps.count).ToArray(),
                setup.Cards.Map((card, index) => card with { Azimuth = Angle.FromRadians(cards[index].azimuth) }));
        }
    }

    private static LightingSetup Standing(LightingSetup setup, float illuminance, shading_light_sky sky, shading_light_rig_lamp[] lamps, Seq<LightRigCard> cards)
        => setup with {
            Illuminance = Illuminance.FromLux(illuminance),
            Mirrored = false,
            Sky = LightSky.Of(sky),
            GradientAcross = 0f,
            GradientUp = 0f,
            Rim = LightingSetup.Unlit.Rim,
            Lamps = toSeq(lamps).Map(LightRigLamp.Of).Filter(static lamp => float.IsFinite(lamp.Stops)).Strict(),
            Cards = cards.Strict(),
        };
}
