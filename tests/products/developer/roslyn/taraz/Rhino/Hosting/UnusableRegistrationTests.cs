using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Hosting;
using Xunit;

namespace Taraz.Tests.Rhino.Hosting;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UnusableRegistrationTests : CodeFixVerifier<HostRegistrationRule, RhinoCodeFix, CSharpCodeFixTest<HostRegistrationRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task UpcastingAnExportedProviderCannotPreventDoubleRegistration()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Collections.Generic;
        using Rhino;
        using Rhino.Display;
        using Rhino.DocObjects;
        using Rhino.Geometry;
        using Rhino.PlugIns;
        using Rhino.Render.CustomRenderMeshes;

        public abstract class Preview : RenderMeshProvider {
            public override string Name => GetType().Name;

            public override bool HasCustomRenderMeshes(MeshType mt, ViewportInfo vp, RhinoDoc doc, Guid id,
                ref Flags flags, PlugIn plugin, DisplayPipelineAttributes attrs) => false;

            public override RenderMeshes RenderMeshes(MeshType mt, ViewportInfo vp, RhinoDoc doc, Guid id,
                List<InstanceObject> ancestry, ref Flags flags, RenderMeshes previous, PlugIn plugin, DisplayPipelineAttributes attrs)
                => previous;
        }

        public sealed class Exported : Preview;
        internal sealed class Local : Preview;

        internal sealed class Loader : PlugIn {
            protected override LoadReturnCode OnLoad(ref string errorMessage) {
                if (errorMessage.Length > 0) return LoadReturnCode.ErrorShowDialog;
                RenderMeshProvider automatic = new Exported();
                RenderMeshProvider manual = new Local();
                RenderMeshProvider.RegisterProvider(manual, this);
                RenderMeshProvider.RegisterProvider({|TRH0112:automatic|}, this);
                return LoadReturnCode.Success;
            }
        }
        """);

    [Fact]
    public Task ADisabledConduitCanEscapeToItsOwnerButCannotDrawAfterItIsDiscarded()
        => VerifyAnalyzerAsync("""
        using Rhino.Display;

        internal sealed class Overlay : DisplayConduit;

        internal static class Overlays {
            internal static Overlay Create() => new Overlay { Enabled = false };

            internal static void Show() {
                _ = new Overlay { Enabled = true };
                _ = {|TRH0112:new Overlay { Enabled = false }|};
            }
        }
        """);

    [Fact]
    public Task PanelConstructionRequiresBothTheGuidAndASupportedConstructor()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Drawing;
        using System.Runtime.InteropServices;
        using Rhino;
        using Rhino.PlugIns;
        using Rhino.UI;

        [Guid("C699201C-45DA-4390-A15F-16309B563605")]
        public sealed class Signed(int serial) : Eto.Forms.Panel {
            public int Serial { get; } = serial;
        }

        [Guid("B02A5259-AF5B-421B-8DC8-93E244C436EE")]
        public sealed class Unsigned(uint serial) : Eto.Forms.Panel {
            public uint Serial { get; } = serial;
        }

        [Guid("AD3F68E3-58CB-40F2-9237-32106FA63241")]
        public sealed class Scoped(Guid instance, RhinoDoc document) : Eto.Forms.Panel {
            public Guid Instance { get; } = instance;
            public RhinoDoc OwnerDocument { get; } = document;
        }

        public sealed class Anonymous : Eto.Forms.Panel;

        internal static class PanelsForDocument {
            internal static void Register(PlugIn plugin, Icon icon) {
                Type signed = typeof(Signed);
                Panels.RegisterPanel(plugin, {|TRH0112:signed|}, nameof(Signed), icon);
                Panels.RegisterPanel(plugin, typeof(Unsigned), nameof(Unsigned), icon);
                Panels.RegisterPanel(plugin, typeof(Scoped), nameof(Scoped), icon);
                Panels.RegisterPanel(plugin, {|TRH0112:typeof(Anonymous)|}, nameof(Anonymous), icon);
            }
        }
        """);
}
