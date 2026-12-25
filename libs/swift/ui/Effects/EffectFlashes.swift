internal import CoreGraphics

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Effect { public var withoutFlashes: Self { self } }

extension EffectChain { public var withoutFlashes: Self { map { effect in effect.withoutFlashes } } }

extension Limited { public var withoutFlashes: Self { Self(base: base.withoutFlashes, limit: limit) } }

extension FieldEffect {
    public var withoutFlashes: Self {
        switch self {
        case .lightning(var bolt):
            bolt.flashesPerSecond = 0
            return .lightning(bolt)
        default: return self
        }
    }
}

extension MediaEffect {
    public var withoutFlashes: Self {
        switch self {
        case .damage(
            let weave, _, let scratches, let seed, let rate, let flickerRate, let weaveRate, let scratchWidth, let scratchWander, let scratchRun, let scratchRate, let scratchOpacity, let hairCount,
            let hairWidth, let hairLength, let hairCurl, let hairRate, let gate, let specks, let dirt, let blotches, let window):
            .damage(
                gateWeave: weave, flicker: 0, scratches: scratches, seed: seed, rate: rate, flickerRate: flickerRate, weaveRate: weaveRate, scratchWidth: scratchWidth, scratchWander: scratchWander,
                scratchRun: scratchRun, scratchRate: scratchRate, scratchOpacity: scratchOpacity, hairCount: hairCount, hairWidth: hairWidth, hairLength: hairLength, hairCurl: hairCurl,
                hairRate: hairRate, gate: gate, specks: specks, dirt: dirt, blotches: blotches, window: window)
        case .blockGlitch(let blockSize, let displacement, let density, let seed, _, let aspect, let split, let corruption, let stops, let levels):
            .blockGlitch(blockSize: blockSize, displacement: displacement, density: density, seed: seed, rate: 0, aspect: aspect, split: split, corruption: corruption, stops: stops, levels: levels)
        default: self
        }
    }
}
