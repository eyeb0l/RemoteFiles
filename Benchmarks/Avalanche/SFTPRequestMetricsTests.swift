#if os(macOS) && REMOTEFILES_SFTP_BENCHMARK
import Foundation
import XCTest
@testable import Citadel

final class SFTPRequestMetricsTests: XCTestCase {
    func testDeferredCloseRequiresAnOKReplyEvenAtZeroOutstanding() throws {
        func capture(_ response: SFTPResponse) throws -> SFTPRequestMetrics.Snapshot {
            SFTPRequestMetrics.start()
            defer { _ = SFTPRequestMetrics.stop() }
            let open = try XCTUnwrap(SFTPRequestMetrics.begin(.opendir(.init(requestId: 1, handle: "/"))))
            SFTPRequestMetrics.finish(open, .success(.handle(.init(requestId: 1, handle: .init()))))
            XCTAssertFalse(try SFTPRequestMetrics.snapshot().handlesDrained())
            let close = try XCTUnwrap(SFTPRequestMetrics.begin(.closeFile(.init(requestId: 2, handle: .init()))))
            SFTPRequestMetrics.finish(close, .success(response))
            return SFTPRequestMetrics.snapshot()
        }
        let ok = try capture(.status(.init(requestId: 2, errorCode: .ok, message: "", languageTag: "")))
        XCTAssertTrue(try ok.handlesDrained())
        let eof = try capture(.status(.init(requestId: 2, errorCode: .eof, message: "", languageTag: "")))
        XCTAssertEqual(eof.operations["CLOSE"]?.eof, 1)
        XCTAssertThrowsError(try eof.handlesDrained())
        let malformed = try capture(.handle(.init(requestId: 2, handle: .init())))
        XCTAssertEqual(malformed.operations["CLOSE"]?.failed, 1)
        XCTAssertThrowsError(try malformed.handlesDrained())
    }

    func testOverlappingRequestsAndOutOfOrderResponsesIncludingEOF() throws {
        SFTPRequestMetrics.start()
        defer { _ = SFTPRequestMetrics.stop() }
        let read = SFTPRequest.read(.init(requestId: 1, handle: .init(), offset: 0, length: 1))
        let close = SFTPRequest.closeFile(.init(requestId: 2, handle: .init()))
        let first = try XCTUnwrap(SFTPRequestMetrics.begin(read))
        let second = try XCTUnwrap(SFTPRequestMetrics.begin(read)) // Same request ID on a different client.
        let third = try XCTUnwrap(SFTPRequestMetrics.begin(close))
        let peak = SFTPRequestMetrics.snapshot()
        SFTPRequestMetrics.finish(second, .success(.status(.init(requestId: 1, errorCode: .eof, message: "", languageTag: ""))))
        SFTPRequestMetrics.finish(third, .failure(SFTPError.connectionClosed))
        SFTPRequestMetrics.finish(first, .failure(SFTPError.connectionClosed))
        let sample = SFTPRequestMetrics.stop()
        XCTAssertEqual(peak.outstanding, 3)
        XCTAssertEqual(sample.total, 3)
        XCTAssertEqual(sample.maximumOutstanding, 3)
        XCTAssertEqual(sample.outstanding, 0)
        XCTAssertEqual(sample.operations["READ"]?.maximumOutstanding, 2)
        XCTAssertEqual(sample.operations["READ"]?.eof, 1)
        XCTAssertEqual(sample.operations["READ"]?.failed, 1)
        XCTAssertEqual(sample.operations["CLOSE"]?.failed, 1)
        for operation in sample.operations.values {
            XCTAssertEqual(operation.outstanding, 0)
            XCTAssertEqual(operation.latencyHistogram.count, sample.latencyBucketUpperBoundsUS.count + 1)
            XCTAssertEqual(operation.latencyHistogram.reduce(0, +), operation.count)
            XCTAssertGreaterThanOrEqual(operation.totalLatencyUS, operation.maximumLatencyUS)
        }
    }

    func testLateCompletionCannotContaminateTheNextSample() throws {
        let request = SFTPRequest.posixRename(.init(requestId: 1, oldPath: "/secret", newPath: "/other"))
        SFTPRequestMetrics.start()
        defer { _ = SFTPRequestMetrics.stop() }
        let first = try XCTUnwrap(SFTPRequestMetrics.begin(request))
        let stopped = SFTPRequestMetrics.stop()
        XCTAssertEqual(stopped.outstanding, 1)
        XCTAssertEqual(stopped.operations["POSIX-RENAME"]?.outstanding, 1)
        XCTAssertNil(SFTPRequestMetrics.begin(request))

        SFTPRequestMetrics.start()
        let link = SFTPRequest.posixRename(.init(requestId: 1, oldPath: "/secret", newPath: "/other",
                                                 request: SFTPMessage.PosixRename.hardLinkName))
        let second = try XCTUnwrap(SFTPRequestMetrics.begin(link))
        SFTPRequestMetrics.finish(first, .failure(SFTPError.connectionClosed))
        XCTAssertEqual(SFTPRequestMetrics.snapshot().outstanding, 1)
        SFTPRequestMetrics.finish(second, .failure(SFTPError.connectionClosed))
        let sample = SFTPRequestMetrics.stop()
        XCTAssertEqual(sample.outstanding, 0)
        XCTAssertEqual(sample.total, 1)
        XCTAssertEqual(sample.operations["HARDLINK"]?.failed, 1)
        XCTAssertNil(sample.operations["POSIX-RENAME"])
        let encoded = try JSONEncoder().encode(sample)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("/secret"))
        let decoded = try JSONDecoder().decode(SFTPRequestMetrics.Snapshot.self, from: encoded)
        XCTAssertEqual(decoded.operations["HARDLINK"]?.latencyHistogram.reduce(0, +), 1)
    }
}
#endif
