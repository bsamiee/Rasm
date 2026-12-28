// --- [OPERATIONS] ----------------------------------------------------------------------

extension Effect {
    public var withoutFlashes: Self { self }
    public var withoutTransparency: Self { self }

    internal func settled(in context: EffectContext) -> Self { context.reduceTransparency ? withoutTransparency : self }
}

extension EffectChain {
    public var withoutFlashes: Self { map { effect in effect.withoutFlashes } }
    public var withoutTransparency: Self { map { effect in effect.withoutTransparency } }
}

extension Limited {
    public var withoutFlashes: Self { Self(base: base.withoutFlashes, limit: limit) }
    public var withoutTransparency: Self { Self(base: base.withoutTransparency, limit: limit) }
}
