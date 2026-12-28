using System.Collections.Concurrent;
using System.Globalization;
using System.Net.Http.Headers;
using System.Net.Mime;
using System.Net;
using System.Text;
using Darkroom.Queue.Runs;
using NodaTime;
using Rasm.RhinoCommon.UI.Notices;
using Rhino.Runtime.Notifications;
using SkiaSharp;
using Xunit;

namespace Darkroom.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class NoticeTests {
    private sealed class Recipient : HttpMessageHandler {
        public ConcurrentQueue<(HttpMethod Method, string? Target, MediaTypeHeaderValue? ContentType, HttpRequestHeaders Headers, byte[] Body)> Requests { get; } = new();

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) {
            HttpContent content = Assert.IsType<HttpContent>(request.Content, exactMatch: false);
            byte[] body = await content.ReadAsByteArrayAsync(cancellationToken);
            Requests.Enqueue((request.Method, request.RequestUri?.PathAndQuery, content.Headers.ContentType, request.Headers, body));
            return new HttpResponseMessage(HttpStatusCode.OK);
        }
    }

    [Fact]
    public async Task AttachingTheFirstPrintMovesTheTextToTheMessageHeaderAndLeavesTheJpegIntact() {
        Recipient recipient = new();
        using HttpClient client = new(recipient);
        const string Topic = "Courtyard/A #2";
        NoticeSettings settings = NoticeSettings.Default with { Topic = Some(Topic), Here = false };
        using SKBitmap swatch = new(3, 2);
        swatch.Erase(SKColors.OrangeRed);
        using SKData encoded = swatch.Encode(SKEncodedImageFormat.Jpeg, 87);
        ReadOnlyMemory<byte> bytes = encoded.ToArray();
        const string Filename = "Courtyard.jpg";
        QueueNotice.Complete finished = new(3, 3, [], None);

        _ = await RhinoHost.RunAsync(NoticeSender.Notify(settings, finished, client: client));
        _ = await RhinoHost.RunAsync(NoticeSender.Notify(settings, finished with { FirstPrint = Some(new PushAttachment(Filename, MediaTypeNames.Image.Jpeg, bytes)) }, client: client));

        Assert.Collection(recipient.Requests,
            sent => {
                Assert.Equal(HttpMethod.Post, sent.Method);
                Assert.Equal(MediaTypeNames.Text.Plain, sent.ContentType?.MediaType);
                Assert.Equal("3 of 3 ready", Encoding.UTF8.GetString(sent.Body));
            },
            sent => {
                Assert.Equal(HttpMethod.Put, sent.Method);
                Assert.Equal(MediaTypeNames.Image.Jpeg, sent.ContentType?.ToString());
                Assert.Equal(Filename, Assert.Single(sent.Headers.GetValues("Filename")));
                Assert.Equal("3 of 3 ready", Assert.Single(sent.Headers.GetValues("Message")));
                Assert.Equal(bytes.ToArray(), sent.Body);
            });
        Assert.All(recipient.Requests, sent => {
            Assert.Equal("/Courtyard%2FA%20%232", sent.Target);
            Assert.Equal("3", Assert.Single(sent.Headers.GetValues("Priority")));
        });
    }

    [Fact]
    public void TheFinishClockCrossesMidnightInTheRecipientsZoneEvenAtQuarterHourOffsets()
        => Assert.All(Enumerable.Range(0, 24 * 60), static minute => {
            DateTimeOffset local = new DateTimeOffset(2026, 12, 31, 0, 0, 0, TimeSpan.FromMinutes(345)).AddMinutes(minute);
            string clock = Wording.FormatClock(Instant.FromDateTimeOffset(local),
                DateTimeZone.ForOffset(Offset.FromTimeSpan(local.Offset)), CultureInfo.GetCultureInfo("en-US"));

            Assert.Equal(TimeOnly.FromDateTime(local.DateTime), TimeOnly.ParseExact(clock, "HH:mm", CultureInfo.InvariantCulture));
        });

    [Fact]
    public void TheNoticeCountsReadyViewsAndNamesTheOmittedViewAndCause() {
        CultureInfo culture = CultureInfo.GetCultureInfo("en-US");
        QueueNotice.Complete all = new(13, 13, [], None);
        QueueNotice.Complete partial = all with { CompletedViews = 12, Skipped = [("L'été {5}", "Façade.exr")] };

        Assert.Equal(Notification.Severity.Info, all.Severity);
        Assert.Equal(Notification.Severity.Warning, partial.Severity);
        Assert.Equal("13 of 13 ready", all.Description(DateTimeZone.Utc, culture));
        Assert.Equal("12 of 13 ready. L'été {5} was left out. Façade.exr", partial.Description(DateTimeZone.Utc, culture));
    }

    [Fact]
    public void AStopIdentifiesTheFirstUnsavedViewAndTheSizeOfTheUnfinishedRun() {
        CultureInfo culture = CultureInfo.GetCultureInfo("en-US");
        QueueNotice.Stopped stop = new(17, 43, Some("North & West"));

        Assert.Equal("Stopped. 17 of 43 saved, Resume starts at North & West", stop.Description(DateTimeZone.Utc, culture));
        Assert.Equal("Stopped. 17 of 43 saved", (stop with { NextView = None }).Description(DateTimeZone.Utc, culture));
    }
}
