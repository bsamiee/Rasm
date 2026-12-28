using System.Globalization;
using System.Reflection;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Video;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MediaRecords {
    internal static Seq<EffectLook<TEffect>> Looks<TEffect, TRecord>(Type presets, Func<TRecord, TEffect> opened) where TEffect : class, IEffect<TEffect> where TRecord : unmanaged
        => toSeq(presets.GetFields(BindingFlags.Public | BindingFlags.Static))
            .Choose(static field => field.GetValue(null) is TRecord preset ? Some((Key: field.Name.Split('_', 3)[^1], Preset: preset)) : None)
            .Map(row => new EffectLook<TEffect>(row.Key, opened(row.Preset)) { Caption = CultureInfo.InvariantCulture.TextInfo.ToTitleCase(row.Key.Replace('_', ' ')) })
            .Filter(static look => !look.State.Equals(TEffect.Default))
            .Strict();
}
