using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Microsoft.Win32;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class DisplayChoice {
    public static readonly DisplayChoice MoreContrast = new();
    public static readonly DisplayChoice LessTransparency = new();
    public static readonly DisplayChoice LessMotion = new();
    public static readonly DisplayChoice WithoutColor = new();

    private static readonly Atom<HashSet<DisplayChoice>> s_raised = Atom(HashSet<DisplayChoice>());
    private static readonly Lazy<Unit> s_watched = new(Watched);

    private static event EventHandler? Raised;

    public static event EventHandler? Changed {
        add {
            _ = s_watched.Value;
            Raised += value;
        }

        remove => Raised -= value;
    }

    public static HashSet<DisplayChoice> Current
        => toHashSet((OperatingSystem.IsMacOS() ? AppKitDisplay.Choices : OperatingSystem.IsWindows() ? WindowsDisplay.Choices : [])
            .Filter(static row => row.Holds).Map(static row => row.Choice));

    // --- [WATCHING]

    private static Unit Watched() {
        _ = s_raised.Swap(static _ => Current);
        return OperatingSystem.IsMacOS() ? AppKitDisplay.Watch() : OperatingSystem.IsWindows() ? WindowsDisplay.Watch() : unit;
    }

    private static void Raise() {
        HashSet<DisplayChoice> next = Current;
        if (s_raised.Value == next) return;
        _ = s_raised.Swap(_ => next);
        foreach (EventHandler handler in Delegate.EnumerateInvocationList(Raised))
            _ = IO.lift(() => handler(null, EventArgs.Empty)).RunSafe().IfFail(static error => Trace.TraceError(error.ToString()));
    }

    // --- [MACOS]

    [SupportedOSPlatform("macos")]
    private static unsafe partial class AppKitDisplay {
        private const string ObjectiveC = "/usr/lib/libobjc.A.dylib";

        private static readonly nint s_library = NativeLibrary.Load("/System/Library/Frameworks/AppKit.framework/AppKit");
        private static readonly nint s_workspace = Send(objc_getClass("NSWorkspace"), sel_registerName("sharedWorkspace"));

        internal static Seq<(bool Holds, DisplayChoice Choice)> Choices
            => Seq(
                (Holds: Asked("accessibilityDisplayShouldIncreaseContrast"), Choice: MoreContrast),
                (Holds: Asked("accessibilityDisplayShouldReduceTransparency"), Choice: LessTransparency),
                (Holds: Asked("accessibilityDisplayShouldReduceMotion"), Choice: LessMotion),
                (Holds: Asked("accessibilityDisplayShouldDifferentiateWithoutColor"), Choice: WithoutColor));

        private static bool Asked(string property) => Holds(s_workspace, sel_registerName(property)) is not 0;

        internal static Unit Watch() {
            nint observing = objc_allocateClassPair(objc_getClass("NSObject"), $"{nameof(DisplayChoice)}{Guid.NewGuid():N}", 0);
            nint changed = sel_registerName("changed:");
            _ = class_addMethod(observing, changed, &Notified, "v@:@");
            objc_registerClassPair(observing);
            Observe(Send(s_workspace, sel_registerName("notificationCenter")), sel_registerName("addObserver:selector:name:object:"),
                Send(observing, sel_registerName("new")), changed,
                *(nint*)NativeLibrary.GetExport(s_library, "NSWorkspaceAccessibilityDisplayOptionsDidChangeNotification"), 0);
            return unit;
        }

        [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
        private static void Notified(nint self, nint command, nint notification) => _ = Try.lift(Raise).Run();

        [LibraryImport(ObjectiveC, StringMarshalling = StringMarshalling.Utf8)]
        private static partial nint objc_getClass(string name);

        [LibraryImport(ObjectiveC, StringMarshalling = StringMarshalling.Utf8)]
        private static partial nint sel_registerName(string name);

        [LibraryImport(ObjectiveC, StringMarshalling = StringMarshalling.Utf8)]
        private static partial nint objc_allocateClassPair(nint superclass, string name, nuint extraBytes);

        [LibraryImport(ObjectiveC, StringMarshalling = StringMarshalling.Utf8)]
        private static partial byte class_addMethod(nint type, nint selector, delegate* unmanaged[Cdecl]<nint, nint, nint, void> body, string encoding);

        [LibraryImport(ObjectiveC)]
        private static partial void objc_registerClassPair(nint type);

        [LibraryImport(ObjectiveC, EntryPoint = "objc_msgSend")]
        private static partial nint Send(nint receiver, nint selector);

        [LibraryImport(ObjectiveC, EntryPoint = "objc_msgSend")]
        private static partial byte Holds(nint receiver, nint selector);

        [LibraryImport(ObjectiveC, EntryPoint = "objc_msgSend")]
        private static partial void Observe(nint center, nint selector, nint observer, nint changed, nint name, nint sender);
    }

    // --- [WINDOWS]

    [SupportedOSPlatform("windows")]
    private static unsafe partial class WindowsDisplay {
        [StructLayout(LayoutKind.Sequential)]
        private struct HighContrast {
            public uint Size;
            public uint Flags;
            public nint Scheme;
        }

        private const uint ReadHighContrast = 0x0042;
        private const uint ReadClientAreaAnimation = 0x1042;
        private const uint HighContrastOn = 1;

        internal static Seq<(bool Holds, DisplayChoice Choice)> Choices {
            get {
                HighContrast contrast = new() { Size = (uint)sizeof(HighContrast) };
                int animates = 1;
                _ = SystemParametersInfoW(ReadHighContrast, contrast.Size, &contrast, 0);
                _ = SystemParametersInfoW(ReadClientAreaAnimation, 0, &animates, 0);
                bool strong = (contrast.Flags & HighContrastOn) is not 0;
                bool opaque = Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "EnableTransparency", 1) is 0;
                return Seq((Holds: strong, Choice: MoreContrast), (Holds: opaque, Choice: LessTransparency), (Holds: animates is 0, Choice: LessMotion), (Holds: strong, Choice: WithoutColor));
            }
        }

        internal static Unit Watch() {
            SystemEvents.UserPreferenceChanged += static (_, _) => Raise();
            return unit;
        }

        [LibraryImport("user32")]
        private static partial int SystemParametersInfoW(uint action, uint size, void* value, uint update);
    }
}
