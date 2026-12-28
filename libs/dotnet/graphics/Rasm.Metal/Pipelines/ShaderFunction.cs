namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ShaderFunction {
    AirLayer, AntialiasSignal, AtmosphereMultipleScattering, AtmosphereOpticalDepth, BrushResolve, CameraMotionBlur, CameraMotionMaximum, CellMeans,
    ChartScaledColors, ClearSky, ClearSkyScattering, CloudLayer, CloudShading, ColorMatchApplied, ColorMatchCurve, ColorMatchDisplaced, ColorMatchSmoothed,
    ColorProgram, Convolution, CornerColors, CubicUpsample, DefocusGather, DefocusLayers, DefocusLimited, DefocusMagnitude, DefocusReduce, DefocusReduceGuided,
    DefocusResolve, DepthMeters, Diffused, Distance, EdgeSourceAlpha, EdgeSourceHue, EdgeSourceSaturation, EdgeSourceValue, EffectPrismDelays,
    EffectPrismPicture, EffectTransitionContainer, EffectTransitionCurtain, EffectTransitionFlat, EffectTransitionGenie, EffectTransitionMelt,
    EffectTransitionMorph, EffectTransitionPage, EffectTransitionPanels, GamutCheck, GlyphInks, HeightNormals, HeightNormalsProjected, HistoryAccumulate,
    HistoryFilter, ImageFirstChannel, ImageSum, ImagingAirlight, ImagingColorMoves, ImagingDefectsFound, ImagingDensity, ImagingDepthVeil, ImagingDisplayHalo,
    ImagingDisplayRespond, ImagingDisplayWear, ImagingDistanceColumns, ImagingDistanceRows, ImagingDistanceSites, ImagingExtremum, ImagingExtremumRuns,
    ImagingFilmClouds, ImagingFilmDevelopment, ImagingFilmDyes, ImagingFilmExposure, ImagingFilmFinish, ImagingFilmGrain, ImagingFilmHalation,
    ImagingFilmInhibition, ImagingFilmPrinting, ImagingFilmProjection, ImagingFilmReduction, ImagingFilmSpread, ImagingFilmTable, ImagingFilmTransmission,
    ImagingFlickerRemoved, ImagingFlowAgreement, ImagingFlowCut, ImagingFlowMatch, ImagingForegroundEstimate, ImagingForegroundMatted, ImagingFringesRemoved,
    ImagingGamutFit, ImagingGlitch, ImagingGrainOrder, ImagingGrainRows, ImagingGuided, ImagingGuidedAverage, ImagingGuidedMoments, ImagingHatching,
    ImagingImpressions, ImagingInkTable, ImagingJpeg, ImagingLampTable, ImagingLayer, ImagingLocalTone, ImagingMotionChoices, ImagingMotionExtremes,
    ImagingNoiseDeviations, ImagingNoiseFiltered, ImagingNoiseHalved, ImagingNoiseMeasurement, ImagingNoiseMerged, ImagingNoiseRestored, ImagingNoiseStabilized,
    ImagingNormalScores, ImagingOrderRows, ImagingOverlaid, ImagingOverprintChart, ImagingPaletteLabels, ImagingPanelFace, ImagingPanelZones, ImagingPeakKey,
    ImagingPlateBits, ImagingPlateDiffusion, ImagingPlateScreens, ImagingPlateSeparations, ImagingPlateTraps, ImagingPrintRelief, ImagingQuantities,
    ImagingRasterMarks, ImagingReferencePicture, ImagingRepairDifferences, ImagingRepaired, ImagingResidualRestored, ImagingScopeCells, ImagingScopeTallies,
    ImagingScopeTally, ImagingScreenOrder, ImagingScreenThresholds, ImagingSelection, ImagingSelectiveGrade, ImagingSeparationTable, ImagingSortKeys,
    ImagingSortMoves, ImagingSortRows, ImagingSorted, ImagingSpreadJoined, ImagingSpreadReduced, ImagingStripes, ImagingStructureTensor, ImagingTapePlay,
    ImagingTapeRecord, ImagingToneCurves, ImagingToneLevels, ImagingToneReduced, ImagingTransfer, ImagingTubeBeam, ImagingTubeFace, ImagingTubeSupply,
    ImagingVideoDecode, ImagingVideoDemodulate, ImagingVideoEncode, ImagingVideoLock, ImagingVideoMeasure, ImagingVideoPatch, ImagingVideoPhase,
    ImagingVideoScan, ImagingVideoSweep, ImagingVideoTransmit, LineResponse, MosaicCells, MosaicSiteMeans, NegativeDesaturation, NoiseMaskRanks,
    NoiseMaskValues, Opaque, PaletteCentroids, PaletteMapped, PbrNeutral, Photocopied, PixelConversion, PopulationCount, PopulationEmit, PopulationPart,
    PopulationRelax, Premultiply, PresentConvert, PresentConvertArray, PresentCopy, PresentCopyArray, PrintedSheet, PrintedSheetMaterial, Quantized, RampTotals,
    Reciprocal, ScannedSheet, SheetRelief, SkyCoarse, SkyKey, SkyMatte, SkyRefine, SpreadResolve, StMap, StarInstrumentReach, StarInstrumentSpread,
    StippleCentroid, StippleDots, StippleLabels, StippleMeasure, StippleSeeds, StippleStamp, TextureDigest, TileTones, ToneCurveLogarithmic, ToneCurveRational,
    ToneCurveSegmented, ToneCurveSigmoid, UnitNormals, Unpremultiply, ViewportMarked, ViewportOccluded, ViewportOcclusionFiltered, ViewportShadowed, Warped,
    WarpedGroup, WatercolorDried, WatercolorLaid, WatercolorSpread,
}
