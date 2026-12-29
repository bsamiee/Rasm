internal import EffectsLayout
internal import Imaging
public import Rendering
internal import SimulationLayout

// --- [VALUES] --------------------------------------------------------------------------

extension DesignCatalog {
    public static let effects: Self = {
        let families: [Self] = [
            .init([LayerBody.self, RegionSheet.self, IndirectLight.self, SpecularSweep.self, NeonTube.self, BledInk.self, AlphaOutline.self]),
            .init([NoiseField.self, Ornament.self, PointGradient.self]),
            [
                "studio": Backdrop<effect_background_studio>.self, "curtains": Backdrop<effect_background_curtains>.self, "strands": Backdrop<effect_background_strands>.self,
                "ridges": Backdrop<effect_background_ridges>.self, "silk": Backdrop<effect_background_silk>.self
            ], .init([FrontMark.self, LiquidLevel.self, PixelLoupe.self, Scrim.self, Spotlight.self, VoiceOrb.self]),
            .init([Blur.self, BackdropBlur.self, GuidedFilter.self, LocalTone.self, Sharpen.self, EdgeMatte.self, Cutout.self, Debanding.self, EdgeAntialias.self, Retouch.self, Deblurring.self]),
            .init([Defocus.self, Diffraction.self, Glare.self, LensFlare.self, LightShafts.self, MotionBlur.self, CameraMotionBlur.self, Relight.self]),
            .init([Grade.self, GainMap.self, ColorMatch.self, FieldPreview.self, ScaledColors.self]),
            .init([Warp.self, Ripple.self, SlitScan.self, Echo.self, PoseHold.self, ColorOffset.self, Emboss.self, PixelSort.self]),
            .init(
                [
                    Warp.Radial.self, Warp.Poles.self, Warp.Brush.self, Warp.Drag.self, Warp.Waves.self, Warp.Turbulence.self, Warp.EdgeCurl.self, Warp.Lattice.self, Warp.Displacement.self,
                    Warp.Motion.self, Warp.Affine.self, Warp.CornerPin.self, Warp.Tilt.self, Warp.Shake.self, Warp.Panorama.self, Warp.Lens.self
                ], under: Warp.self), .init([WornFilm.self, FilmPhotograph.self, PlayedVideo.self, DisplayFace.self, Datamosh.self, BlockGlitch.self, SavedPicture.self, PrintedSheet.self]),
            .init([Painting.self, Kuwahara.self, Stipple.self, Mosaic.self, GlyphMosaic.self, Contours.self, HatchedLines.self]),
            .init([
                Sky.self, Starfield.self, AuroraCurtains.self, Lightning.self, GroundWeather.self, Volumes.self, Caustics.self, OceanSurface.self, PaneDrops.self, Precipitation.self,
                LiquidParticles.self
            ]), .init([ParticleSystem.self, Ribbons.self, TrailAgents.self, Population.self, Reaction.self, Crystals.self, Fluid.self]), ["outline": PlacedOutline.self], .init([Swirl.self]),
            ["solved": FieldReading.self, "clip": ClipSource.self], .init([ShallowWater.self, Waves.self, PointerPush.self]),
            .init([
                simulation_particle_shape_source.self, simulation_particle_grid_source.self, simulation_particle_child_source.self, simulation_particle_gravity.self, simulation_particle_water.self,
                simulation_particle_air.self, simulation_particle_turbulence.self, simulation_particle_attraction.self, simulation_particle_flock.self, simulation_particle_limit.self,
                simulation_particle_burning.self, simulation_particle_heat.self, simulation_particle_move.self, simulation_particle_collision.self, simulation_particle_end.self,
                simulation_particle_look.self, simulation_particle_reading.self, simulation_fluid_source.self, simulation_body.self, effect_volume.self, effect_sky_fog.self, effect_cloud_deck.self,
                effect_cloud_drawing.self
            ])
        ]
        return families.reduce([:], +)
    }()
}
