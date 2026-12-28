using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class ConeKind {
    public static readonly ConeKind Long = new("long", axis: Vector3.UnitX, anchor: Vector3.UnitZ);
    public static readonly ConeKind Medium = new("medium", axis: Vector3.UnitY, anchor: Vector3.UnitZ);
    public static readonly ConeKind Short = new("short", axis: Vector3.UnitZ, anchor: Vector3.UnitX);

    private static readonly Matrix4x4 s_cones = Gamut.Columns(static xyz => new Vector3(
        Vector3.Dot(new(0.210576f, 0.855098f, -0.0396983f), xyz), Vector3.Dot(new(-0.417076f, 1.17726f, 0.0722496f), xyz), 0.516573f * xyz.Z));

    internal Vector3 Axis { get; }
    internal Vector3 Anchor { get; }

    internal Fin<Matrix4x4> Missing(Gamut working, float severity)
        => from response in Fin.Succ(working.ToXyz * s_cones)
           from inverse in ColorTransform.Affine.Inverted(response)
           let normal = Vector3.Cross(Vector3.Transform(Vector3.One, response), Vector3.Transform(Anchor, response))
           from seen in Fault.Unless(Vector3.Dot(normal, Axis) is not 0f, ImagingReason.Degenerate, this)
           select response * Gamut.Columns(cones => cones - severity * (Vector3.Dot(normal, cones) / Vector3.Dot(normal, Axis)) * Axis) * inverse;
}

public sealed record ColorVision(ConeKind Cone, [property: Description("Share of the cone's response lost")][property: Range(0f, 1f)] float Severity = 1f)
    : IEffect<ColorVision>, IDomains<ColorVision> {
    public static ColorVision Default { get; } = new(ConeKind.Medium);

    public static Seq<EffectLook<ColorVision>> Looks { get; } = [
        new("Protanopia", new ColorVision(ConeKind.Long)), new("Deuteranopia", Default), new("Tritanopia", new ColorVision(ConeKind.Short)),
        new("Deuteranomaly Corrected", new ColorVision(ConeKind.Medium, 0.6f) { Corrected = true }),
    ];

    public static Seq<DomainRule<ColorVision>> Domains { get; } = [DomainRule.Of(static (ColorVision state) => state.Severity, static _ => Scale.Percent)];

    [Description("Moves the lost difference into colors the eye still tells apart, in place of showing the loss")]
    public bool Corrected { get; init; }

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Severity is 0f ? Option<EffectResult>.None : Cone.Missing(context.Working, Severity).Map(seen => EffectResult.Graded(input, new ColorTransform.Affine(
            Corrected ? Gamut.Columns(rgb => rgb + Moved(rgb - Vector3.Transform(rgb, seen))) : seen)));

    private Vector3 Moved(Vector3 lost) => (lost + new Vector3(0.7f * Vector3.Dot(lost, Cone.Axis))) * (Vector3.One - Cone.Axis);
}
