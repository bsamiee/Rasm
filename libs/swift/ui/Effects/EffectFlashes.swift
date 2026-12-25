internal import CoreGraphics

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Effect { public var withoutFlashes: Self { self } }

extension EffectChain { public var withoutFlashes: Self { map(\.withoutFlashes) } }

extension Limited { public var withoutFlashes: Self { Self(base: base.withoutFlashes, limit: limit) } }
