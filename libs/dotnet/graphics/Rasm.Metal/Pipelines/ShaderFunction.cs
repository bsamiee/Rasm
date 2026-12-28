namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ShaderFunction {
    AirLayer, AtmosphereMultipleScattering, AtmosphereOpticalDepth, BrushResolve, CameraMotionBlur, CameraMotionMaximum, CellMeans, ChartScaledColors, ClearSky,
    ClearSkyScattering, CloudLayer, CloudShading, ColorMatchApplied, ColorMatchCurve, ColorMatchDisplaced, ColorMatchSmoothed, ColorProgram, CornerColors,
    DefocusGather, DefocusLayers, DefocusLimited, DefocusMagnitude, DefocusReduce, DefocusReduceGuided, DefocusResolve, DepthMeters, Diffused, Distance,
    EffectPrismDelays, EffectPrismPicture, EffectTransitionContainer, EffectTransitionCurtain, EffectTransitionFlat, EffectTransitionGenie,
    EffectTransitionMelt, EffectTransitionMorph, EffectTransitionPage, EffectTransitionPanels, GamutCheck, GlyphInks, HeightNormals, HeightNormalsProjected,
    ImageSum, ImagingAirlight, ImagingAntialiasSignal, ImagingCoherentLines, ImagingColorMoves, ImagingCorrelation, ImagingCubicUpsample, ImagingDefectsFound,
    ImagingDensity, ImagingDepthVeil, ImagingDisplayHalo, ImagingDisplayRespond, ImagingDisplayWear, ImagingDistanceColumns, ImagingDistanceRows,
    ImagingDistanceSites, ImagingEdgeResponse, ImagingExtremum, ImagingExtremumRuns, ImagingFilmClouds, ImagingFilmDevelopment, ImagingFilmDyes,
    ImagingFilmExposure, ImagingFilmFinish, ImagingFilmGrain, ImagingFilmHalation, ImagingFilmInhibition, ImagingFilmPrinting, ImagingFilmProjection,
    ImagingFilmReduction, ImagingFilmSpread, ImagingFilmTransmission, ImagingFlickerRemoved, ImagingFlowAgreement, ImagingFlowCut, ImagingFlowMatch,
    ImagingForegroundEstimate, ImagingForegroundMatted, ImagingFringesRemoved, ImagingGamutFit, ImagingGlitch, ImagingGrainOrder, ImagingGrainRows,
    ImagingGuided, ImagingGuidedAverage, ImagingGuidedMoments, ImagingHatching, ImagingImpressions, ImagingInkTable, ImagingJpegGeneration, ImagingLampTable,
    ImagingLayer, ImagingLineResponse, ImagingLines, ImagingLocalTone, ImagingMotionChoices, ImagingMotionExtremes, ImagingNoiseDeviations,
    ImagingNoiseFiltered, ImagingNoiseHalved, ImagingNoiseMeasurement, ImagingNoiseMerged, ImagingNoiseRestored, ImagingNoiseStabilized, ImagingNormalScores,
    ImagingOrderRows, ImagingOutlineClaim, ImagingOverlaid, ImagingOverprintChart, ImagingPaletteLabels, ImagingPanelFace, ImagingPanelZones, ImagingPeakKey,
    ImagingPlateBits, ImagingPlateDiffusion, ImagingPlateScreens, ImagingPlateSeparations, ImagingPlateTraps, ImagingPrintRelief, ImagingQuantities,
    ImagingRasterMarks, ImagingReferencePicture, ImagingRepairDifferences, ImagingRepaired, ImagingResidualRestored, ImagingScopeCells, ImagingScopeTallies,
    ImagingScopeTally, ImagingScreenOrder, ImagingScreenThresholds, ImagingSelection, ImagingSelectiveGrade, ImagingSeparationTable, ImagingSharpen,
    ImagingSortKeys, ImagingSortMoves, ImagingSortRows, ImagingSorted, ImagingSpreadJoined, ImagingSpreadReduced, ImagingStripeWaves, ImagingStripes, ImagingStructureGather,
    ImagingStructureSpread, ImagingStructureTensor, ImagingTapePlay, ImagingTapeRecord, ImagingToneCurves, ImagingToneLevels, ImagingToneReduced,
    ImagingTransfer, ImagingTubeBeam, ImagingTubeFace, ImagingTubeSupply, ImagingVideoDecode, ImagingVideoDemodulate, ImagingVideoEncode, ImagingVideoLock,
    ImagingVideoMeasure, ImagingVideoPatch, ImagingVideoPhase, ImagingVideoScan, ImagingVideoSweep, ImagingVideoTransmit, MosaicCells, MosaicSiteMeans,
    NegativeDesaturation, NoiseMaskRanks, NoiseMaskValues, Opaque, PaletteCentroids, PaletteMapped, PbrNeutral, Photocopied, PixelConversion, PopulationRelax,
    Premultiply, PresentConvert, PresentConvertArray, PresentCopy, PresentCopyArray, PrintedSheet, PrintedSheetMaterial, Quantized, RampTotals, Reciprocal,
    ScannedSheet, SheetRelief, SkyCoarse, SkyKey, SkyMatte, SkyRefine, SpreadResolve, StMap, StarInstrumentReach, StarInstrumentSpread, StippleCentroid,
    StippleDots, StippleLabels, StippleMeasure, StippleSeeds, StippleStamp, TextureDigest, TileTones, ToneCurveLogarithmic, ToneCurveRational,
    ToneCurveSegmented, ToneCurveSigmoid, UnitNormals, Unpremultiply, ViewportMarked, ViewportOccluded, ViewportOcclusionFiltered, ViewportShadowed, Warped,
    WarpedGroup, WatercolorDried, WatercolorLaid, WatercolorSpread,
}
