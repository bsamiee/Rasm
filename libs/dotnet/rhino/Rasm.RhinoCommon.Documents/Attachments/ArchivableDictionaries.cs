using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Attachments;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ArchivableDictionaries {
    private static readonly Guid s_shared = new(0x2544A64E, 0x220D, 0x4D65, 0xB8, 0xD4, 0x61, 0x1B, 0xB5, 0x7B, 0x46, 0xC7);

    extension(CommonObject owner) {
        internal Option<UserDictionary> SharedDictionary
            => owner.HasUserData ? toSeq(owner.UserData.OfType<UserDictionary>()).Find(static data => data.GetType().GUID == s_shared) : None;

        public ArchivableDictionary AttachedDictionary
            => owner.SharedDictionary.Map(static shared => shared.Dictionary).IfNone(static () => new ArchivableDictionary());
    }

    extension(ArchivableDictionary dictionary) {
        public Fin<Option<T>> Find<T>(string key) where T : notnull
            => (dictionary.TryGetValue(key, out object held), held, typeof(T).IsEnum) switch {
                (false, _, _) => Option<T>.None,
                (true, string text, true) => Enum.TryParse(typeof(T), text, ignoreCase: true, out object? parsed)
                    && (Enum.IsDefined(typeof(T), parsed) || typeof(T).IsDefined(typeof(FlagsAttribute), inherit: false))
                    ? Conversions.Cast<T>(parsed, key).Map(Some)
                    : Fault.Of(RhinoReason.Mismatched, (key, text, typeof(T))),
                (true, byte or sbyte or short or ushort or int or uint or long or ulong, true) =>
                    Try.lift(() => Convert.ChangeType(held, Enum.GetUnderlyingType(typeof(T)), CultureInfo.InvariantCulture))
                        .Run()
                        .MapFail(error => Fault.Of(RhinoReason.Mismatched, (key, held, typeof(T)), inner: error))
                        .Bind(converted => Enum.IsDefined(typeof(T), converted) || typeof(T).IsDefined(typeof(FlagsAttribute), inherit: false)
                            ? Conversions.Cast<T>(Enum.ToObject(typeof(T), converted), key).Map(Some)
                            : Fault.Of(RhinoReason.Mismatched, (key, held, typeof(T)))),
                (true, _, _) => Conversions.Cast<T>(held, key).Map(Some),
            };

        public Fin<T> Required<T>(string key) where T : notnull => dictionary.Find<T>(key).Bind(found => found.ToFin(Fault.Of(RhinoReason.Missing, key)));

        public Fin<Unit> Put<T>(string key, T value) where T : notnull {
            Fin<bool> accepted = value switch {
                bool held => dictionary.Set(key, held),
                byte held => dictionary.Set(key, held),
                sbyte held => dictionary.Set(key, held),
                short held => dictionary.Set(key, held),
                ushort held => dictionary.Set(key, held),
                int held => dictionary.Set(key, held),
                uint held => dictionary.Set(key, held),
                long held => dictionary.Set(key, held),
                float held => dictionary.Set(key, held),
                double held => dictionary.Set(key, held),
                Guid held => dictionary.Set(key, held),
                string held => dictionary.Set(key, held),
                Color held => dictionary.Set(key, held),
                System.Drawing.Point held => dictionary.Set(key, held),
                PointF held => dictionary.Set(key, held),
                Rectangle held => dictionary.Set(key, held),
                RectangleF held => dictionary.Set(key, held),
                Size held => dictionary.Set(key, held),
                SizeF held => dictionary.Set(key, held),
                System.Drawing.Font held => dictionary.Set(key, held),
                Rhino.Geometry.Interval held => dictionary.Set(key, held),
                Point2d held => dictionary.Set(key, held),
                Point3d held => dictionary.Set(key, held),
                Point4d held => dictionary.Set(key, held),
                Vector2d held => dictionary.Set(key, held),
                Vector3d held => dictionary.Set(key, held),
                BoundingBox held => dictionary.Set(key, held),
                Ray3d held => dictionary.Set(key, held),
                Transform held => dictionary.Set(key, held),
                Plane held => dictionary.Set(key, held),
                Line held => dictionary.Set(key, held),
                Point3f held => dictionary.Set(key, held),
                Vector3f held => dictionary.Set(key, held),
                ArchivableDictionary held => dictionary.Set(key, held),
                MeshingParameters held => dictionary.Set(key, held),
                GeometryBase held => dictionary.Set(key, held),
                ObjRef held => dictionary.Set(key, held),
                IEnumerable<bool> held => dictionary.Set(key, held),
                IEnumerable<byte> held => dictionary.Set(key, held),
                IEnumerable<sbyte> held => dictionary.Set(key, held),
                IEnumerable<short> held => dictionary.Set(key, held),
                IEnumerable<int> held => dictionary.Set(key, held),
                IEnumerable<float> held => dictionary.Set(key, held),
                IEnumerable<double> held => dictionary.Set(key, held),
                IEnumerable<Guid> held => dictionary.Set(key, held),
                IEnumerable<string> held => dictionary.Set(key, held),
                IEnumerable<ObjRef> held => dictionary.Set(key, held),
                IEnumerable<GeometryBase> held => dictionary.Set(key, held),
                Enum held => dictionary.Set(key, held.ToString()),
                _ => Fault.Of(RhinoReason.Mismatched, (key, typeof(T))),
            };
            return accepted.Bind(set => Fault.Unless(set, RhinoReason.Declined, key));
        }

        internal bool Covers(ArchivableDictionary wanted)
            => wanted.All(pair => dictionary.TryGetValue(pair.Key, out object held) && (held, pair.Value) switch {
                (ArchivableDictionary left, ArchivableDictionary right) => left.Version == right.Version && left.Count == right.Count && left.Covers(right),
                (GeometryBase left, GeometryBase right) => GeometryBase.GeometryEquals(left, right),
                var (left, right) => Conversions.Same(left, right),
            });

        public Fin<Unit> Erase(string key)
            => Fault.Unless(!dictionary.ContainsKey(key) || (dictionary.Set(key, val: false) && dictionary.Remove(key)), RhinoReason.Unwritable, key);
    }
}
