#r "Grasshopper"

using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using Grasshopper;
using Rhino;

static bool Listening(int port) {
    using var client = new TcpClient();
    try {
        client.Connect(IPAddress.Loopback, port);
        return true;
    } catch (SocketException error) when (error.SocketErrorCode == SocketError.ConnectionRefused) {
        return false;
    }
}

static string Start(Uri server) {
    var directory = Path.GetDirectoryName(AppDomain.CurrentDomain.GetAssemblies().FirstOrDefault(static assembly => assembly.GetName().Name == "Hops")?.Location)
        ?? throw new InvalidOperationException("Load the installed Hops package before starting its worker.");
    var contents = Path.GetDirectoryName(Path.GetDirectoryName(Environment.ProcessPath)) ?? throw new InvalidOperationException("Open the Mac app bundle.");
    var worker = new ProcessStartInfo(Path.Combine(directory, "compute.geometry", "compute.geometry")) {
        WorkingDirectory = directory,
        ArgumentList = { $"-port:{server.Port}", $"-rhinosysdir:{Path.Combine(contents, "Frameworks")}", $"-childof:{Environment.ProcessId}" },
    };
    worker.Environment.Remove("RHINO_TOKEN");
    using var process = Process.Start(worker) ?? throw new InvalidOperationException("Compute could not start.");
    return $"Starting Compute for this Rhino session (PID {process.Id}). Wait for {new Uri(server, "version")} before solving.";
}

RhinoApp.WriteLine((OperatingSystem.IsMacOS(), Instances.Settings.GetValue("Hops:UseLocalServer", true), Uri.TryCreate(Instances.Settings.GetValue("Hops:Servers", string.Empty), UriKind.Absolute, out var server)) switch {
    (false, _, _) => "Use the Hops local server on Windows.",
    (_, true, _) => "Hops manages its own server. Select a direct server to use this command.",
    (_, _, true) when server is { Scheme: "http", IsLoopback: true, IsDefaultPort: false, AbsolutePath: "/" } =>
        Listening(server.Port) ? $"Port {server.Port} is in use. Inspect {new Uri(server, "version")} before solving." : Start(server),
    _ => "Choose one HTTP loopback server with an explicit port in Hops preferences.",
});
