internal import EffectsLayout
internal import Imaging
public import Rendering
internal import SimulationLayout

// --- [VALUES] --------------------------------------------------------------------------

extension DesignCatalog {
    public static let effects: Self = {
        let families: [Self] = [layers, backgrounds, interface, filters, camera, color, warping, pictures, scenes, solvers, designs, rows]
        return families.reduce([:]) { held, family in held + family }
    }()

    private static let layers: Self = [
        "layer_body": LayerBody.self, "region_sheet": RegionSheet.self, "indirect_light": IndirectLight.self, "specular_sweep": SpecularSweep.self, "neon_tube": NeonTube.self,
        "bled_ink": BledInk.self, "alpha_outline": AlphaOutline.self
    ]

    private static let backgrounds: Self = [
        "noise_field": NoiseField.self, "ornament": Ornament.self, "point_gradient": PointGradient.self, "studio": Backdrop<effect_background_studio>.self,
        "curtains": Backdrop<effect_background_curtains>.self, "strands": Backdrop<effect_background_strands>.self, "ridges": Backdrop<effect_background_ridges>.self,
        "silk": Backdrop<effect_background_silk>.self
    ]

    private static let interface: Self = [
        "front_mark": FrontMark.self, "liquid_level": LiquidLevel.self, "pixel_loupe": PixelLoupe.self, "scrim": Scrim.self, "spotlight": Spotlight.self, "voice_orb": VoiceOrb.self
    ]

    private static let filters: Self = [
        "blur": Blur.self, "backdrop_blur": BackdropBlur.self, "guided_filter": GuidedFilter.self, "local_tone": LocalTone.self, "sharpen": Sharpen.self, "edge_matte": EdgeMatte.self, "cutout": Cutout.self,
        "debanding": Debanding.self, "edge_antialias": EdgeAntialias.self, "retouch": Retouch.self, "deblurring": Deblurring.self
    ]

    private static let camera: Self = [
        "defocus": Defocus.self, "diffraction": Diffraction.self, "glare": Glare.self, "lens_flare": LensFlare.self, "light_shafts": LightShafts.self, "motion_blur": MotionBlur.self,
        "camera_motion_blur": CameraMotionBlur.self, "relight": Relight.self
    ]

    private static let color: Self = ["grade": Grade.self, "gain_map": GainMap.self, "color_match": ColorMatch.self, "field_preview": FieldPreview.self, "scaled_colors": ScaledColors.self]

    private static let warping: Self = [
        "warp": Warp.self, "ripple": Ripple.self, "slit_scan": SlitScan.self, "echo": Echo.self, "pose_hold": PoseHold.self, "color_offset": ColorOffset.self, "emboss": Emboss.self,
        "pixel_sort": PixelSort.self, "warp_radial": Warp.Radial.self,
        "warp_poles": Warp.Poles.self, "warp_brush": Warp.Brush.self, "warp_drag": Warp.Drag.self, "warp_waves": Warp.Waves.self, "warp_turbulence": Warp.Turbulence.self,
        "warp_edge_curl": Warp.EdgeCurl.self, "warp_lattice": Warp.Lattice.self, "warp_displacement": Warp.Displacement.self, "warp_motion": Warp.Motion.self, "warp_affine": Warp.Affine.self,
        "warp_corner_pin": Warp.CornerPin.self, "warp_tilt": Warp.Tilt.self, "warp_shake": Warp.Shake.self, "warp_panorama": Warp.Panorama.self, "warp_lens": Warp.Lens.self
    ]

    private static let pictures: Self = [
        "worn_film": WornFilm.self, "film_photograph": FilmPhotograph.self, "played_video": PlayedVideo.self, "display_face": DisplayFace.self, "datamosh": Datamosh.self,
        "block_glitch": BlockGlitch.self, "saved_picture": SavedPicture.self, "printed_sheet": PrintedSheet.self, "painting": Painting.self, "kuwahara": Kuwahara.self, "stipple": Stipple.self,
        "mosaic": Mosaic.self, "glyph_mosaic": GlyphMosaic.self, "contours": Contours.self, "hatched_lines": HatchedLines.self
    ]

    private static let scenes: Self = [
        "sky": Sky.self, "starfield": Starfield.self, "aurora_curtains": AuroraCurtains.self, "lightning": Lightning.self, "ground_weather": GroundWeather.self, "volumes": Volumes.self,
        "caustics": Caustics.self, "ocean_surface": OceanSurface.self, "pane_drops": PaneDrops.self, "precipitation": Precipitation.self, "liquid_particles": LiquidParticles.self
    ]

    private static let solvers: Self = [
        "particle_system": ParticleSystem.self, "ribbons": Ribbons.self, "trail_agents": TrailAgents.self, "population": Population.self, "reaction": Reaction.self, "crystals": Crystals.self, "fluid": Fluid.self
    ]

    private static let designs: Self = ["outline": PlacedOutline.self, "swirl": Swirl.self, "solved": FieldReading.self, "clip": ClipSource.self, "shallow_water": ShallowWater.self, "waves": Waves.self, "pointer_push": PointerPush.self]

    private static let rows: Self = [
        "simulation_particle_shape_source": simulation_particle_shape_source.self, "simulation_particle_grid_source": simulation_particle_grid_source.self,
        "simulation_particle_child_source": simulation_particle_child_source.self, "simulation_particle_gravity": simulation_particle_gravity.self,
        "simulation_particle_water": simulation_particle_water.self, "simulation_particle_air": simulation_particle_air.self, "simulation_particle_turbulence": simulation_particle_turbulence.self,
        "simulation_particle_attraction": simulation_particle_attraction.self, "simulation_particle_flock": simulation_particle_flock.self, "simulation_particle_limit": simulation_particle_limit.self,
        "simulation_particle_burning": simulation_particle_burning.self, "simulation_particle_heat": simulation_particle_heat.self, "simulation_particle_move": simulation_particle_move.self,
        "simulation_particle_collision": simulation_particle_collision.self, "simulation_particle_end": simulation_particle_end.self, "simulation_particle_look": simulation_particle_look.self,
        "simulation_particle_reading": simulation_particle_reading.self, "simulation_fluid_source": simulation_fluid_source.self, "simulation_body": simulation_body.self,
        "effect_volume": effect_volume.self, "effect_sky_fog": effect_sky_fog.self, "effect_cloud_deck": effect_cloud_deck.self, "effect_cloud_drawing": effect_cloud_drawing.self
    ]
}
