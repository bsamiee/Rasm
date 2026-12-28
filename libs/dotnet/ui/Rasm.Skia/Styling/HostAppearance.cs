using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Microsoft.Win32;
using Rasm.Editing.Quantities;
using Rasm.Skia.Input;
using Rasm.Typography;

namespace Rasm.Skia.Styling;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("How the machine of a person looks, reads and times things. A host states its colors and typeface, and the rest where its system says otherwise")]
public sealed record HostAppearance(ColorScheme ColorScheme, TextStyle TextStyle, FontCatalog Fonts) {
    public TextStyle CodeStyle { get; init; } = TextStyle.Tabular;
    public float TextSize { get; init; } = 13f;
    public float ControlHeight { get; init; } = 22f;
    [Description("Radius of a corner as a share of the height of its control")]
    public float CornerShare { get; init; } = Rounding.Standard.Share;
    public QuantityFormat Format { get; init; } = new(CultureInfo.CurrentUICulture);
    public HashSet<DisplayChoice> Choices { get; init; }
    [Description("Brightest white of the display over the white of paper")]
    public float Headroom { get; init; } = 1f;
    public ModifierConvention Modifiers { get; init; } = ModifierConvention.Current;
    [Description("Time between two steps of a key or a button that is held")]
    public NodaTime.Duration Repeat { get; init; } = NodaTime.Duration.FromSeconds(1d / 30d);
    [Description("Rest of the pointer before help shows")]
    public NodaTime.Duration HelpDelay { get; init; } = NodaTime.Duration.FromMilliseconds(700);
    [Description("How long a press stays down before it counts as held")]
    public NodaTime.Duration HoldDelay { get; init; } = NodaTime.Duration.FromMilliseconds(500);
    [Description("How long the first stroke of a chord waits for the next")]
    public NodaTime.Duration ChordDelay { get; init; } = NodaTime.Duration.FromSeconds(2);
    [Description("How long a message stays, at least and for each character")]
    public (NodaTime.Duration Least, NodaTime.Duration Each) ReadingTime { get; init; } = (NodaTime.Duration.FromSeconds(3), NodaTime.Duration.FromMilliseconds(60));

    public Fin<SolvedTheme> Solved() => Theme.Of(this).Solved(this);

    [Description("Theme of the host with the changes of the caller")]
    public Fin<SolvedTheme> Solved(Func<Theme, Theme> styled) => styled(Theme.Of(this)).Solved(this);
}

[Description("What a person asks of every display, as the system states it")]
[SmartEnum]
public sealed partial class DisplayChoice {
    public static readonly DisplayChoice MoreContrast = new(StyleState.MoreContrast);
    public static readonly DisplayChoice LessTransparency = new(StyleState.LessTransparency);
    public static readonly DisplayChoice LessMotion = new(StyleState.LessMotion);
    public static readonly DisplayChoice WithoutColor = new(StyleState.WithoutColor);

    private static readonly Atom<HashSet<DisplayChoice>> s_raised = Atom(HashSet<DisplayChoice>());
    private static readonly Atom<Option<EventHandler>> s_heard = Atom(Option<EventHandler>.None);
    private static readonly Lazy<Unit> s_watched = new(Watched);

    internal StyleState State { get; }

    public static event EventHandler? Changed {
        add {
            _ = s_watched.Value;
            _ = s_heard.Swap(held => Optional(held.ValueUnsafe() + value));
        }

        remove => s_heard.Swap(held => Optional(held.ValueUnsafe() - value));
    }

    public static HashSet<DisplayChoice> Current
        => toHashSet((OperatingSystem.IsMacOS() ? AppKitDisplay.Choices : OperatingSystem.IsWindows() ? WindowsDisplay.Choices : [])
            .Filter(static row => row.Holds).Map(static row => row.Choice));

    // --- [WATCHING]

    private static Unit Watched() {
        HashSet<DisplayChoice> initial = Current;
        _ = s_raised.Swap(_ => initial);
        return OperatingSystem.IsMacOS() ? AppKitDisplay.Watch() : OperatingSystem.IsWindows() ? WindowsDisplay.Watch() : unit;
    }

    private static void Raise() {
        HashSet<DisplayChoice> next = Current;
        if (s_raised.Value == next) return;
        _ = s_raised.Swap(_ => next);
        foreach (EventHandler handler in Delegate.EnumerateInvocationList(s_heard.Value.ValueUnsafe()))
            _ = IO.lift(() => handler(sender: null, EventArgs.Empty)).RunSafe().IfFail(static error => Trace.TraceError(error.ToString()));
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
        private readonly record struct HighContrast(uint Size, uint Flags, nint Scheme);

        private const uint ReadHighContrast = 0x0042;
        private const uint ReadClientAreaAnimation = 0x1042;
        private const uint HighContrastOn = 1;

        internal static Seq<(bool Holds, DisplayChoice Choice)> Choices {
            get {
                HighContrast contrast = new((uint)sizeof(HighContrast), Flags: 0, Scheme: 0);
                int animates;
                _ = SystemParametersInfoW(ReadHighContrast, contrast.Size, &contrast, 0);
                bool reduced = SystemParametersInfoW(ReadClientAreaAnimation, 0, &animates, 0) is not 0 && animates is 0;
                bool strong = (contrast.Flags & HighContrastOn) is not 0;
                bool opaque = Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "EnableTransparency", 1) is 0;
                return Seq((Holds: strong, Choice: MoreContrast), (Holds: opaque, Choice: LessTransparency), (Holds: reduced, Choice: LessMotion), (Holds: strong, Choice: WithoutColor));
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
