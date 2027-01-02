internal import CoreFoundation
internal import CoreGraphics
internal import CoreText
internal import DarwinExports
internal import DarwinExportsABI
internal import Foundation
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct DocumentResult: Decodable {
    struct Container: Decodable {
        struct Text: Decodable {
            private enum CodingKeys: CodingKey {
                case transcript
                case detectedData
            }

            let transcript: String
            let holdsDetectedData: Bool

            init(from decoder: any Decoder) throws(any Error) {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                (transcript, holdsDetectedData) = try (fields.decode(String.self, forKey: .transcript), fields.contains(.detectedData))
            }
        }

        let text: Text
    }

    let documents: [Container]
}

private struct Refusal: Decodable {
    struct Failure: Decodable {
        let reason: String
        let values: [String]
    }

    private enum CodingKeys: String, CodingKey { case failure = "$error" }

    let failure: Failure
}

private struct Transcript: Decodable { let text: String }

private func recognitionResponse<Response: Decodable>(
    to options: String, for image: CGImage, from recognize: (CGImage, Span<UInt8>, UnsafeMutablePointer<CFString?>) -> RecognitionStatus
) throws(any Error) -> Response {
    let bytes = Array(options.utf8) + [0xFF]
    let (status, reply) = withUnsafeTemporaryAllocation(of: CFString?.self, capacity: 1) { slot in
        let result = unsafe slot.baseAddress.unsafelyUnwrapped
        let status = unsafe recognize(image, bytes.span.extracting(droppingLast: 1), result)
        return unsafe (status, result.move() as String?)
    }
    #expect(status == RecognitionStatus.ready)
    let json = try #require(reply)
    return try JSONDecoder().decode(Response.self, from: Data(json.utf8))
}

private func renderTextImage(_ text: String, height: Int = 160) throws(any Error) -> CGImage {
    let width = 640
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let maybeContext = unsafe CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue))
    let context = try #require(maybeContext)
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let font = CTFontCreateWithName("Helvetica" as CFString, 48, nil)
    let attributes: [NSAttributedString.Key: Any] = [
        kCTFontAttributeName as NSAttributedString.Key: font, kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(red: 0, green: 0, blue: 0, alpha: 1)
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    context.textPosition = CGPoint(x: 32, y: 60)
    CTLineDraw(line, context)
    return try #require(context.makeImage())
}

// --- [TESTS] ---------------------------------------------------------------------------

struct TextRecognitionTests {
    @Test(arguments: [("", true), (#","detectsData":false"#, false)]) func recognizesSmallTextWithinTheCountedBuffer(option: String, holdsDetectedData: Bool) throws(any Error) {
        let image = try renderTextImage("FOLIO 2026", height: 1600)
        let options = #"{"languages":["en-US"],"words":["FOLIO"],"minimumTextHeightFraction":0,"level":null\#(option)}"#
        let found: DocumentResult = try unsafe recognitionResponse(to: options, for: image, from: DarwinExportsABI.recognizeDocument)
        let document = try #require(found.documents.first { $0.text.transcript.contains("FOLIO") })
        #expect(document.text.holdsDetectedData == holdsDetectedData)
    }

    @Test func aLanguageVisionReadsNoneOfIsNamedEvenBesideAnEscapedNul() throws(any Error) {
        let options = #"{"languages":["en-US","tlh"],"words":["a\u0000b"]}"#
        let refusal: Refusal = try unsafe recognitionResponse(to: options, for: renderTextImage("FOLIO"), from: DarwinExportsABI.recognizeText)
        #expect(refusal.failure.reason == "unsupported")
        #expect(refusal.failure.values.elementsEqual(["tlh"]))
    }

    @Test(arguments: ["Accurate", "Fast"]) func recognizesRenderedText(level: String) throws(any Error) {
        let image = try renderTextImage("FOLIO 2026")
        let options = #"{"languages":["en-US"],"words":["FOLIO"],"level":"\#(level)","detectsData":null}"#
        let transcripts: [Transcript] = try unsafe recognitionResponse(to: options, for: image, from: DarwinExportsABI.recognizeText)
        #expect(transcripts.contains { $0.text.contains("FOLIO") })
    }
}
