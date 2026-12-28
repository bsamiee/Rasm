public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Imaging_film_burning {
    public func passes(from picture: any MTLTexture, into light: any MTLTexture, following stream: Pass.Plan.Stream? = nil) -> [Pass] {
        [.plan(plan(reading: [.picture: .texture(picture)], writing: [.transmitted: .texture(light)], stream: stream))]
    }

    public func plan(
        reading: [imaging_film_burn_role: Pass.Plan.Resource?], writing: [imaging_film_burn_role: Pass.Plan.Resource] = [:], making: Set<imaging_film_burn_role> = [],
        stream: Pass.Plan.Stream? = nil
    ) -> Pass.Plan { Pass.Plan(imaging_film_burn_plan, self, reading: reading, writing: writing, making: making, stream: stream, library: .imaging) }
}
