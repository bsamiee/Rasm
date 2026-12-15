// Run from Rhino's ScriptEditor after Grasshopper 1 loads the Mac Hops package.
#r "Grasshopper"

using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net.Sockets;
using Grasshopper;
using Rhino;

static bool Listening(int port)
{
    using var client = new TcpClient();
    try
    {
        client.Connect(System.Net.IPAddress.Loopback, port);
        return true;
    }
    catch (SocketException error) when (error.SocketErrorCode == SocketError.ConnectionRefused)
    {
        return false;
    }
}

static string Start(Uri server)
{
    var package = AppDomain.CurrentDomain.GetAssemblies().FirstOrDefault(assembly => assembly.GetName().Name == "Hops")?.Location;
    var directory = Path.GetDirectoryName(package) ?? throw new InvalidOperationException("Open Grasshopper 1 with the Hops package installed.");
    var contents = Path.GetDirectoryName(Path.GetDirectoryName(Environment.ProcessPath)) ?? throw new InvalidOperationException("Open the Mac app bundle.");
    var worker = new ProcessStartInfo(Path.Combine(directory, "compute.geometry", "compute.geometry"))
    {
        UseShellExecute = false,
        WorkingDirectory = directory,
        ArgumentList = { $"-port:{server.Port}", $"-rhinosysdir:{contents}/Frameworks", $"-childof:{Environment.ProcessId}" },
    };
    worker.Environment.Remove("RHINO_TOKEN");
    using var process = Process.Start(worker) ?? throw new InvalidOperationException("Compute could not start.");
    return $"Starting Compute for this Rhino session (PID {process.Id}). Wait for {server}version before solving.";
}

RhinoApp.WriteLine((OperatingSystem.IsMacOS(), Instances.Settings.GetValue("Hops:UseLocalServer", true),
    Uri.TryCreate(Instances.Settings.GetValue("Hops:Servers", string.Empty), UriKind.Absolute, out var server)) switch
{
    (false, _, _) => "Use the Hops local server on Windows.",
    (_, true, _) => "Hops manages its own server. Select a direct server to use this command.",
    (_, _, true) when server is { Scheme: "http", IsLoopback: true, IsDefaultPort: false, AbsolutePath: "/" } =>
        Listening(server.Port) ? $"Port {server.Port} is in use. Inspect {server}version before solving." : Start(server),
    _ => "Choose one HTTP loopback server with an explicit port in Hops preferences.",
});
