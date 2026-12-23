using System.Collections.Generic;
using Rasm.RhinoCommon.Settings;
using Rasm.Traversals;
using Rasm.Skia.Editing;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Settings;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SettingDefaultTests {
    [Fact]
    public Task EveryRegisteredDefaultReadsBackAsTheValueItWasRegisteredWith() {
        Guid id = Guid.NewGuid();
        string scope = $"{nameof(SettingDefaultTests)}-{id:N}";
        SettingsNode node = SettingsNode.Application.Child(scope);
        return RhinoHost.RunAsync((
            from objects in Defaulted(new Key.Named(nameof(ObjectType)), ObjectType.AnyObject)
            from identifier in Defaulted(new Key.Named(nameof(Guid)), id)
            from point in Defaulted(new Key.Named(nameof(System.Drawing.Point)), new System.Drawing.Point(3, -4))
            from pairs in Defaulted(new Key.Named(nameof(KeyValuePair)), new[] { KeyValuePair.Create(nameof(Key), nameof(Guid)) })
            select unit).Ensuring(SettingsNode.Application.Delete(scope)));

        IO<Unit> Defaulted<T>(Key key, T fallback) where T : notnull
            => from registered in Preference.Of(new PreferenceSource.Node(node), key, fallback).Read
               from held in node.Default<T>(key)
               from read in IO.lift(() => Assert.Equal(fallback, Assert.Single(held.ToSeq())))
               select unit;
    }
}
