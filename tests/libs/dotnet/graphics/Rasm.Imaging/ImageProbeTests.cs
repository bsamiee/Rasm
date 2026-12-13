using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Text.Json;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ImageProbeTests {
    [Fact]
    public async Task VerboseWorkerReturnsItsReply() {
        using CancellationTokenSource deadline = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        deadline.CancelAfter(TimeSpan.FromSeconds(15));
        await using ImageProbeFixture probe = Worker(0);
        ImageReport result = await probe.ReadImageAsync("verbose", unassociatedAlpha: false, deadline.Token);
        Assert.Equal("verbose", result.Format);
    }

    [Fact]
    public async Task MalformedOutputCannotBecomeTheNextReply() {
        using CancellationTokenSource deadline = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        deadline.CancelAfter(TimeSpan.FromSeconds(15));
        await using ImageProbeFixture probe = Worker(0);
        InvalidOperationException failure = await Assert.ThrowsAsync<InvalidOperationException>(() => probe.ReadImageAsync("malformed", unassociatedAlpha: false, deadline.Token));
        Assert.IsType<JsonException>(failure.InnerException, exactMatch: false);

        ImageReport result = await probe.ReadImageAsync("next", unassociatedAlpha: false, deadline.Token);
        Assert.Equal("next", result.Format);
    }

    [Fact]
    public async Task InterruptedWorkerClosesItsConnectionAndTheNextRequestGetsItsOwnReply() {
        using CancellationTokenSource deadline = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        deadline.CancelAfter(TimeSpan.FromSeconds(15));
        using TcpListener rendezvous = new(IPAddress.Loopback, 0);
        rendezvous.Start();
        await using ImageProbeFixture probe = Worker(((IPEndPoint)rendezvous.LocalEndpoint).Port);
        using CancellationTokenSource interrupted = CancellationTokenSource.CreateLinkedTokenSource(deadline.Token);

        Task<OperationCanceledException> pending = Assert.ThrowsAnyAsync<OperationCanceledException>(() => probe.ReadImageAsync("paused", unassociatedAlpha: false, interrupted.Token));
        using TcpClient connection = await rendezvous.AcceptTcpClientAsync(deadline.Token);
        await interrupted.CancelAsync();
        await pending;
        Assert.Equal(0, await connection.GetStream().ReadAsync(new byte[1], deadline.Token));

        ImageReport result = await probe.ReadImageAsync("next", unassociatedAlpha: false, deadline.Token);
        Assert.Equal("next", result.Format);
    }

    private static ImageProbeFixture Worker(int port)
        => new("uv", AppContext.BaseDirectory, [
            "run", "--locked", "--no-sync", "python", "-I", "-c",
            """
            import json
            import socket
            import sys

            for line in sys.stdin:
                path = json.loads(line)["path"]
                match path:
                    case "paused":
                        with socket.create_connection(("127.0.0.1", int(sys.argv[1]))) as client:
                            client.recv(1)
                    case "verbose":
                        sys.stderr.write("codec warning\n" * 8192)
                        sys.stderr.flush()
                    case "malformed":
                        print("unexpected output", flush=True)
                print(json.dumps({"ok": True, "result": {
                    "format": path, "width": 1, "height": 1, "channelNames": ["R"],
                    "bitsPerSample": 8, "unassociatedAlpha": 0, "dtype": "uint8", "pixels": [0], "attributes": {}
                }}), flush=True)
            """,
            port.ToString(CultureInfo.InvariantCulture),
        ]);
}
