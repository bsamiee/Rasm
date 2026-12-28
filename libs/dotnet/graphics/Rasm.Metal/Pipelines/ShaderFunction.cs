namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ShaderFunction {
    AirLayer, AtmosphereMultipleScattering, AtmosphereOpticalDepth, BrushResolve, ChartScaledColors, ClearSky, ClearSkyScattering, CloudLayer, CloudShading,
    ColorMatchApplied, ColorMatchCurve, ColorMatchDisplaced, ColorMatchSmoothed, ColorProgram, ColorProgramFragment, CornerColors, DefocusGather, DefocusLayers,
    DefocusLimited, DefocusMagnitude, DefocusReduce, DefocusReduceGuided, DefocusResolve, DepthMeters, Diffused, Distance, EffectPrismDelays,
    EffectPrismPicture, EffectTransitionContainer, EffectTransitionCurtain, EffectTransitionFlat, EffectTransitionGenie, EffectTransitionMelt,
    EffectTransitionMorph, EffectTransitionPage, EffectTransitionPanels, GamutCheck, ImagingAntialiasSignal, ImagingCoherentLines, ImagingColorMoves,
    ImagingCorrelation, ImagingCubicUpsample, ImagingDefectsFound, ImagingDensity, ImagingDepthVeil, ImagingDigest, ImagingEdgeMatte, ImagingEdgeResponse,
    ImagingExtremum, ImagingExtremumRuns, ImagingFilmClouds, ImagingFilmDevelopment, ImagingFilmDyes, ImagingFilmExposure, ImagingFilmFinish, ImagingFilmGrain,
    ImagingFilmHalation, ImagingFilmInhibition, ImagingFilmPrinting, ImagingFilmProjection, ImagingFilmReduction, ImagingFilmSpread, ImagingFilmTransmission,
    ImagingFlickerRemoved, ImagingFlowAgreement, ImagingFlowCut, ImagingFlowMatch, ImagingForegroundEstimate, ImagingForegroundMatted, ImagingFringesRemoved,
    ImagingGamutFit, ImagingGlitch, ImagingJpegGeneration, ImagingLineResponse, ImagingMotionChoices, ImagingMotionExtremes, ImagingNoiseDeviations,
    ImagingNoiseFiltered, ImagingNoiseHalved, ImagingNoiseMeasurement, ImagingNoiseMerged, ImagingNoiseRestored, ImagingNoiseStabilized, ImagingOutlineClaim,
    ImagingOverlaid, ImagingPatches, ImagingPeakKey, ImagingReferencePicture, ImagingRepairDifferences, ImagingRepaired, ImagingResidualRestored,
    ImagingScopeCells, ImagingScopeTallies, ImagingSelectiveGrade, ImagingSharpen, ImagingSpreadJoined, ImagingSpreadReduced, ImagingStructureTensor,
    ImagingTransfer, NegativeDesaturation, NoiseMaskRanks, NoiseMaskValues, Opaque, PaletteMapped, PbrNeutral, PixelConversion, PopulationRelax, Premultiply,
    PresentConvert, PresentConvertArray, PresentCopy, PresentCopyArray, Quantized, RampTotals, Reciprocal, SpreadResolve, StarInstrumentReach,
    StarInstrumentSpread, StippleCentroid, StippleDots, StippleLabels, StippleMeasure, StippleSeeds, StippleStamp, ToneCurveLogarithmic, ToneCurveRational,
    ToneCurveSegmented, ToneCurveSigmoid, UnitNormals, Unpremultiply, ViewportMarked, ViewportOccluded, ViewportOcclusionFiltered, ViewportShadowed,
    WatercolorDried, WatercolorLaid, WatercolorSpread, ImagingWarp, ImagingWarpPlaces, ImagingWarpStrokes,
}
