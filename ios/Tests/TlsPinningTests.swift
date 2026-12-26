import XCTest
@testable import native_workmanager

/// Checks the hand-built SubjectPublicKeyInfo pins against values produced by `openssl`.
///
/// Expected pins come from
/// `openssl pkey -in KEY -pubout -outform DER | openssl dgst -sha256 -binary | base64`,
/// and the raw keys are the bytes `SecKeyCopyExternalRepresentation` returns for those keys
/// (PKCS#1 for RSA, an uncompressed point for EC). Same vectors as kmpworkmanager's
/// `TlsPinningSpkiTest`, re-checked with openssl for this file.
///
/// Up to 1.11.1 the RSA-2048 header was wrong and RSA-3072 had none, so `rsa2048` and
/// `rsa3072` below fail on that code: a correctly pinned host using either key refused every
/// connection.
final class TlsPinningTests: XCTestCase {

    func testRsa2048PinMatchesOpenssl() {
        assertPin("sha256/3O30eEZUVlDX220TcZp/aUHDSt2Rd21D9/BHbHq63+w=",
                  "MIIBCgKCAQEAtQ2QqfOPvdQsDX6z7+5XJQNnNIRhjQ8Sd0joQjSNfu2s8mCzyeWw0Wyark/ASg2Fi5YMu9B4" +
                  "KUF9Jsx4C/dUcmIICBFS7X0AdRC3kSC9n/C9U6/LHNGYphjezpS5lu+sWJ1+BsXsabZqa0K3SCpmSXXmHz95" +
                  "qDjLM63STH4JVS7CvuBOTkhkw+soycN2rLqQVoi7+wKwArkY3/L0DGp+yFPxSESTsrWIoIVfaFA5/Io5QW/x" +
                  "ghAkM8uXaOzgAqM2UPiiCYG7N5uKc16eNU0nxq530gqe+Zcgq58NPOLbQONzEuSd4dhmfuwSHCoXBUBEAKgQ" +
                  "YGkd6+Onkei2LGXDewIDAQAB")
    }

    func testRsa3072PinMatchesOpenssl() {
        assertPin("sha256/76aj267tgrDU5CbW0afczb6E+ypJ41ts5LJZ7I+VfsE=",
                  "MIIBigKCAYEAjifFGFXxhON9FZIOjzlal8ah+sZWWk0UboyptdfZ+8FesSSlvOX91IbYubvOoRjv8oasUbwm" +
                  "fKSQUxR2vpnoxV0ORIRSc6welbAm40JBNQ6uhdJJHm7PpZ7eseijD7eVYDRIAk+ZtvbI9TBny6+PWci3Phda" +
                  "m8k7rMgqJjH477PmSrrMJzNJS6VSVpzzjmRMbZ+yeGaTwpEaHX9omf3tqcyg2X0t2GB+4EoM2hU51vFB7BL8" +
                  "h76SqzjTp4eqGegLez1hxeuzVRsug0UT7REo4WNbH/tv7PP9TrrgvBeRMJhB7W2cjQ30H1a4uRHdByXmTYU0" +
                  "mRV1tsHB9vBWDIwprqn8zpN77KLbzCmTfuA9pNdF4jmji6H2Sc4jEF6osUS6nJmdJeAUygs4OWD6/GgKIIXi" +
                  "ZJKHOey6mgxcXvKVRyVUVeWBeRmcFv2XljRr/0mILVN8jkdNP7iXrChTJchyJhfjyytQYC8kqOEqYUAdUgyO" +
                  "UGtxVJcKncY9HV+URWYpAgMBAAE=")
    }

    func testRsa4096PinMatchesOpenssl() {
        assertPin("sha256/SwqNCA6iF2TgXuWBZn3r4MzrWU8q7wLKD9BLddqILEI=",
                  "MIICCgKCAgEAqckz2uHFUobhWEH15saT/QjI/UaCg2e21b+AC00l4yhTVN7n/iCAt/MeShzDIncUz9PheqnI" +
                  "+Z0qCyjnh0iRQ1eGpHzcgi6K7I1hTGCbTyEye+B3Bdv5X1vgf7Ri+XUkr9r4kf2D7SEYnMrJOi2ipVH/JbZc" +
                  "YSkdUDD9+3MSXalIlmxuXasLPSfH3wv119HxKWXaYTQlT2649+R4j/whQVo8IE6qIQYpji0HMBOuIkEFPz5V" +
                  "Yi7KpLlv6FdwGTOB3/UXwfvFy7JU1GaTkt3qmbDKn51ToTPC/3+tfuLIK2dueK+4eKypDP+8fQTAR025W/OF" +
                  "Gw8T2/ExDuEAGdMEbx5zzLApa9qNcX3nlBdF5puC6Zqarnu5/SQTZ2dO3coBJApW3qcaHTAjQtXC+Mht5GtC" +
                  "kM1aIBcBcgD0fN7SUIt4ggNqiJlVHbWkKLnmxY90MQ3Bpy+xj0MMVKTD+gQ4KbAk43D6VO+2yf5b+l4Q+vr8" +
                  "Vkjl8lAreMvdYIFfNjKJbAJ8Cjjx08ry6cuCLRM1Tt2ZTSMISpXGjlgMHj0kY6nzCtXMYZo6rBfBjZFl93PF" +
                  "l7xF+j7pVDQtgLfwnp8WJb27qqSWBIwfa0yDHXbrZBtGRB+iJ37cqMGx6wCq/MmsfKZUOmVwvm8heLrZRApB" +
                  "NQqhINQRHDmV04O9VBTyxx0CAwEAAQ==")
    }

    func testEcP256PinMatchesOpenssl() {
        assertPin("sha256/ZOVgItZYhJYw3HyKI9ChfLE2dbgH/0uwoy76WCdxAnI=",
                  "BDPcQmyrMjko4oO+IyTOcLV/sGCol+dI6eJN0Dxwf5R7jmrC09t4+b1oIQIcIEGvqZc4d01sPT6mybOU7MzW" +
                  "SxM=")
    }

    func testEcP384PinMatchesOpenssl() {
        assertPin("sha256/x/D6SCLk0/SIjIPES03PCUUATtiiatRE2uxThWrVQlg=",
                  "BCMbzEp3MwTkN/ogMVyO6jihLrfUSxYWExmMVTtT/MivrxF0X4PFGtYlfGNR+SVVcbRxJ1psPPQqY7LNsY43" +
                  "ZdYOpqhmzuQZJUFxxe+3FvOBeKNoJ+RGeqLtWinOuAzUPg==")
    }

    func testUnknownKeyShapesHaveNoPin() {
        XCTAssertNil(TlsPin.spkiPin(forRawKey: Data()))
        XCTAssertNil(TlsPin.spkiPin(forRawKey: Data(repeating: 0x04, count: 133)), "EC P-521 is not supported")
        // One byte off a supported size: the header's embedded length would be wrong.
        XCTAssertNil(TlsPin.spkiPin(forRawKey: Data(repeating: 0x30, count: 269)))
        XCTAssertNil(TlsPin.spkiPin(forRawKey: Data(repeating: 0x30, count: 271)))
        // A 65-byte RSA-shaped key is not an EC point.
        XCTAssertNil(TlsPin.spkiPin(forRawKey: Data(repeating: 0x30, count: 65)))
    }

    func testTimingSafeEqual() {
        XCTAssertTrue(TlsPin.timingSafeEqual("sha256/abc=", "sha256/abc="))
        XCTAssertFalse(TlsPin.timingSafeEqual("sha256/abc=", "sha256/abd="))
        XCTAssertFalse(TlsPin.timingSafeEqual("sha256/abc=", "sha256/abc"))
    }

    private func assertPin(_ expected: String, _ rawKeyBase64: String,
                           file: StaticString = #filePath, line: UInt = #line) {
        guard let raw = Data(base64Encoded: rawKeyBase64) else {
            return XCTFail("bad base64 in test vector", file: file, line: line)
        }
        XCTAssertEqual(TlsPin.spkiPin(forRawKey: raw), expected, file: file, line: line)
    }
}
