/*
Copyright NetFoundry Inc.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

https://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/
import XCTest
import CZitiPrivate
@testable import CZiti

/// Exercises `ZitiUrlProtocol` intercept bookkeeping against a real (but never connected) uv loop.
///
/// The loop is driven manually with `UV_RUN_NOWAIT` so each test controls exactly which callbacks run.
/// No test lets the loop run an idle phase while a request is queued, so nothing ever tries to dial.
class ZitiUrlProtocolTests: XCTestCase {
    var ziti:Ziti!

    // without a context nothing keeps the loop alive, and uv_run() returns without processing anything
    var keepAlive:UnsafeMutablePointer<uv_timer_t>!

    // set when a test detects freed memory linked into the loop, so tearDown() doesn't run it
    var loopCorrupted = false

    override func setUp() {
        super.setUp()
        ziti = Ziti("test-id", ["https://ctrl.example.com:443"], name: nil, caPool: nil)
        keepAlive = UnsafeMutablePointer<uv_timer_t>.allocate(capacity: 1)
        keepAlive.initialize(to: uv_timer_t())
        uv_timer_init(ziti.loop, keepAlive)
        uv_timer_start(keepAlive, { _ in }, 60_000, 0)
        ZitiUrlProtocol.ziti = ziti
        ZitiUrlProtocol.intercepts = [:]
        ZitiUrlProtocol.reqs = []
        ZitiIntercept.releasePending = []
    }

    override func tearDown() {
        if !loopCorrupted {
            ZitiUrlProtocol.intercepts.values.forEach { $0.close() }
            keepAlive.withMemoryRebound(to: uv_handle_t.self, capacity: 1) { uv_close($0, nil) }
            runLoopOnce()
            keepAlive.deinitialize(count: 1)
            keepAlive.deallocate()
        } // else leak the loop's handles rather than crash the test run
        ZitiUrlProtocol.intercepts = [:]
        ZitiUrlProtocol.reqs = []
        ZitiIntercept.releasePending = []
        ZitiUrlProtocol.ziti = nil
        ziti = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func runLoopOnce() {
        uv_run(ziti.loop, UV_RUN_NOWAIT)
    }

    private func isClosing(_ intercept:ZitiIntercept) -> Bool {
        return withUnsafeMutablePointer(to: &intercept.clt.proc) {
            $0.withMemoryRebound(to: uv_handle_t.self, capacity: 1) { uv_is_closing($0) != 0 }
        }
    }

    private func service(_ name:String, _ configs:String) throws -> ZitiService {
        let json = "{\"name\":\"\(name)\",\"id\":\"\(name)-id\",\"permFlags\":\(ZITI_CAN_DIAL),\(configs)}"
        return try JSONDecoder().decode(ZitiService.self, from: Data(json.utf8))
    }

    private func urlService(_ name:String, _ scheme:String, _ host:String, _ port:Int) throws -> ZitiService {
        return try service(name, "\"ziti-url-client.v1\":{\"scheme\":\"\(scheme)\",\"hostname\":\"\(host)\",\"port\":\(port)}")
    }

    private func interceptService(_ name:String, _ host:String, _ port:Int) throws -> ZitiService {
        return try service(name, """
            "intercept.v1":{"protocols":["tcp"],"addresses":["\(host)"],"portRanges":[{"low":\(port),"high":\(port)}]}
            """)
    }

    private func add(_ svc:ZitiService) {
        ZitiUrlProtocol.addOrUpdateService(svc, ziti, 10000)
    }

    /// runs client notifications, which `ZitiUrlProtocol` queues on the thread that called `startLoading()`
    private func runClientThread() {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
    }

    // MARK: - removeService (issue #343)

    func testRemoveServiceClosesRemovedIntercepts() throws {
        let svcA = try urlService("svcA", "http", "a.example.com", 8080)
        add(svcA)
        add(try interceptService("svcB", "b.example.com", 9000))

        let a = try XCTUnwrap(ZitiUrlProtocol.intercepts["http://a.example.com:8080"])
        let bHttp = try XCTUnwrap(ZitiUrlProtocol.intercepts["http://b.example.com:9000"])
        let bHttps = try XCTUnwrap(ZitiUrlProtocol.intercepts["https://b.example.com:9000"])

        ZitiUrlProtocol.removeService(svcA)

        XCTAssertNil(ZitiUrlProtocol.intercepts["http://a.example.com:8080"])
        XCTAssertTrue(isClosing(a), "removed intercept must close its uv handle before it is released")
        XCTAssertTrue(ZitiIntercept.releasePending.contains(a), "removed intercept must be kept alive until its close callback")

        XCTAssertFalse(isClosing(bHttp))
        XCTAssertFalse(isClosing(bHttps))
        XCTAssertEqual(ZitiUrlProtocol.intercepts.count, 2)

        runLoopOnce()
        XCTAssertFalse(ZitiIntercept.releasePending.contains(a), "close callback should release the intercept")
    }

    /// Issue #343: removing a service freed its intercept while the intercept's idle handle was still active
    /// in the loop, so the next iteration crashed in uv__run_idle.
    ///
    /// The use-after-free itself only reliably crashes under ASan, so this checks for the condition that causes it
    /// and does not run the loop if it is present.
    func testRemoveServiceDoesNotFreeInterceptWithActiveIdleHandle() throws {
        let svc = try urlService("svc", "http", "a.example.com", 8080)
        add(svc)

        // a queued request starts the intercept's idle handle
        let zup = ZitiUrlProtocol(request: URLRequest(url: URL(string: "http://a.example.com:8080/x")!),
                                  cachedResponse: nil, client: nil)
        zup.startLoading()
        runLoopOnce()

        weak var weakIntercept:ZitiIntercept?
        autoreleasepool {
            let intercept = ZitiUrlProtocol.intercepts["http://a.example.com:8080"]
            XCTAssertNotNil(intercept)
            if let intercept = intercept {
                XCTAssertTrue(withUnsafeMutablePointer(to: &intercept.clt.proc) {
                    $0.withMemoryRebound(to: uv_handle_t.self, capacity: 1) { uv_is_active($0) != 0 }
                }, "idle handle should be active with a queued request")
            }
            weakIntercept = intercept

            ZitiUrlProtocol.removeService(svc)
        }

        guard weakIntercept != nil else {
            loopCorrupted = true
            XCTFail("intercept was freed with its idle handle still in the loop. the next loop iteration would crash in uv__run_idle")
            return
        }
        autoreleasepool {
            XCTAssertTrue(isClosing(weakIntercept!), "intercept must close its idle handle before it is released")
        }

        // the intercept is released once the loop runs its close callback
        autoreleasepool { runLoopOnce() }
        XCTAssertNil(weakIntercept, "intercept should be released after its close callback")
    }

    func testRemoveServiceWithQueuedRequestCancelsAndReleasesRequest() throws {
        let svc = try urlService("svc", "http", "a.example.com", 8080)
        add(svc)

        // queue a request on the intercept. startLoading() dispatches to the loop, and the loop's idle phase
        // runs before the async ops are processed, so the request is left queued with the idle handle active
        let zup = ZitiUrlProtocol(request: URLRequest(url: URL(string: "http://a.example.com:8080/x")!),
                                  cachedResponse: nil, client: nil)
        zup.startLoading()
        runLoopOnce()
        XCTAssertTrue(zup.started)
        XCTAssertNotNil(zup.req)
        XCTAssertTrue(ZitiUrlProtocol.reqs.contains(zup))

        // this is the scenario from #343. without the fix the intercept is freed with an active idle handle
        // and the next loop iteration crashes in uv__run_idle
        ZitiUrlProtocol.removeService(svc)
        runLoopOnce()
        runLoopOnce()

        XCTAssertTrue(zup.finished, "request cancelled by intercept close should be marked finished")
        XCTAssertTrue(ZitiIntercept.releasePending.isEmpty)

        zup.stopLoading()
        runLoopOnce()
        XCTAssertFalse(ZitiUrlProtocol.reqs.contains(zup), "failed request should be released after stopLoading()")
    }

    // MARK: - interceptByHostAndPort

    func testInterceptByHostAndPortOnlyClosesReplacedScheme() throws {
        // https on port 80 can only come from a url config, and is not replaced by an intercept on port 80
        add(try urlService("svcUrl", "https", "h.example.com", 80))
        add(try urlService("svcOld", "http", "h.example.com", 80))
        let https80 = try XCTUnwrap(ZitiUrlProtocol.intercepts["https://h.example.com:80"])
        let oldHttp80 = try XCTUnwrap(ZitiUrlProtocol.intercepts["http://h.example.com:80"])

        add(try interceptService("svcTun", "h.example.com", 80))

        let newHttp80 = try XCTUnwrap(ZitiUrlProtocol.intercepts["http://h.example.com:80"])
        XCTAssertEqual(newHttp80.name, "svcTun")
        XCTAssertTrue(isClosing(oldHttp80), "replaced intercept should be closed")
        XCTAssertFalse(isClosing(newHttp80))

        let stillHttps80 = try XCTUnwrap(ZitiUrlProtocol.intercepts["https://h.example.com:80"])
        XCTAssertTrue(stillHttps80 === https80)
        XCTAssertEqual(stillHttps80.name, "svcUrl")
        XCTAssertFalse(isClosing(stillHttps80), "intercept that was not replaced must not be closed")
    }

    func testInterceptByHostAndPortReplacesBothSchemesOnNonStandardPort() throws {
        add(try interceptService("svcOld", "h.example.com", 8443))
        let oldHttp = try XCTUnwrap(ZitiUrlProtocol.intercepts["http://h.example.com:8443"])
        let oldHttps = try XCTUnwrap(ZitiUrlProtocol.intercepts["https://h.example.com:8443"])

        add(try interceptService("svcNew", "h.example.com", 8443))

        XCTAssertTrue(isClosing(oldHttp))
        XCTAssertTrue(isClosing(oldHttps))
        XCTAssertEqual(ZitiUrlProtocol.intercepts["http://h.example.com:8443"]?.name, "svcNew")
        XCTAssertEqual(ZitiUrlProtocol.intercepts["https://h.example.com:8443"]?.name, "svcNew")
        XCTAssertEqual(ZitiUrlProtocol.intercepts.values.filter { isClosing($0) }.count, 0)
    }

    // MARK: - startLoading

    func testStartLoadingWithoutInterceptFailsRequest() throws {
        let client = TestClient()
        let zup = ZitiUrlProtocol(request: URLRequest(url: URL(string: "http://a.example.com:8080/x")!),
                                  cachedResponse: nil, client: client)
        zup.startLoading()
        runLoopOnce()

        XCTAssertNil(zup.req)
        XCTAssertTrue(zup.finished, "request without an intercept should be marked finished")
        runClientThread()
        XCTAssertEqual((client.error as NSError?)?.code, Ziti.ZITI_SERVICE_UNAVAILABLE)

        zup.stopLoading()
        runLoopOnce()
        XCTAssertFalse(ZitiUrlProtocol.reqs.contains(zup), "failed request should be released after stopLoading()")
    }

    /// tlsuv won't send a body on a GET, but the Content-Length header would still go out. fail the request instead
    func testStartLoadingWithBodyOnGetFailsRequest() throws {
        add(try urlService("svc", "http", "a.example.com", 8080))
        var request = URLRequest(url: URL(string: "http://a.example.com:8080/x")!)
        request.httpMethod = "GET"
        request.httpBody = Data("body".utf8)
        request.setValue("4", forHTTPHeaderField: "Content-Length")

        let client = TestClient()
        let zup = ZitiUrlProtocol(request: request, cachedResponse: nil, client: client)
        zup.startLoading()
        runLoopOnce()

        XCTAssertNil(zup.req, "no request should be queued to tlsuv")
        XCTAssertTrue(zup.finished)
        runClientThread()
        XCTAssertNotNil(client.error)

        zup.stopLoading()
        runLoopOnce()
        XCTAssertFalse(ZitiUrlProtocol.reqs.contains(zup), "failed request should be released after stopLoading()")
    }

    func testUnsupportedBodyError() {
        var request = URLRequest(url: URL(string: "http://a.example.com:8080/x")!)
        XCTAssertNil(ZitiIntercept.unsupportedBodyError(request), "GET without a body")

        request.httpBody = Data()
        XCTAssertNil(ZitiIntercept.unsupportedBodyError(request), "GET with an empty body")

        request.httpBody = Data("x".utf8)
        XCTAssertNotNil(ZitiIntercept.unsupportedBodyError(request), "GET with a body")
        request.httpMethod = "HEAD"
        XCTAssertNotNil(ZitiIntercept.unsupportedBodyError(request), "HEAD with a body")

        request.httpBody = nil
        request.httpBodyStream = InputStream(data: Data("x".utf8))
        XCTAssertNotNil(ZitiIntercept.unsupportedBodyError(request), "HEAD with a body stream")

        request.httpMethod = "GET"
        request.setValue("0", forHTTPHeaderField: "Content-Length")
        XCTAssertNil(ZitiIntercept.unsupportedBodyError(request), "GET with an empty body stream")
        request.setValue("1", forHTTPHeaderField: "Content-Length")
        XCTAssertNotNil(ZitiIntercept.unsupportedBodyError(request), "GET with a body stream")

        for method in ["POST", "PUT", "PATCH", "DELETE"] {
            request.httpMethod = method
            XCTAssertNil(ZitiIntercept.unsupportedBodyError(request), method)
        }
    }

    /// a 303 is followed with a GET, which must not carry the original body or Content-Length
    func testRedirect303DropsBody() throws {
        var request = URLRequest(url: URL(string: "http://a.example.com:8080/x")!)
        request.httpMethod = "POST"
        request.httpBody = Data("body".utf8)
        request.setValue("4", forHTTPHeaderField: "Content-Length")
        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        request.setValue("yes", forHTTPHeaderField: "X-Other")
        let url = URL(string: "http://a.example.com:8080/y")!

        let r303 = try XCTUnwrap(ZitiUrlProtocol.redirectRequest(request, url, 303))
        XCTAssertEqual(r303.httpMethod, "GET")
        XCTAssertNil(r303.httpBody)
        XCTAssertNil(r303.value(forHTTPHeaderField: "Content-Length"))
        XCTAssertNil(r303.value(forHTTPHeaderField: "Content-Type"))
        XCTAssertEqual(r303.value(forHTTPHeaderField: "X-Other"), "yes")
        XCTAssertNil(ZitiIntercept.unsupportedBodyError(r303))

        let r307 = try XCTUnwrap(ZitiUrlProtocol.redirectRequest(request, url, 307))
        XCTAssertEqual(r307.httpMethod, "POST")
        XCTAssertEqual(r307.httpBody, request.httpBody)
        XCTAssertEqual(r307.value(forHTTPHeaderField: "Content-Length"), "4")

        request.httpMethod = "HEAD"
        request.httpBody = nil
        XCTAssertEqual(ZitiUrlProtocol.redirectRequest(request, url, 303)?.httpMethod, "HEAD", "a 303 keeps a HEAD")
    }

    /// URLSession hands the protocol a POST body as a stream, which was used up sending the original request
    func testRedirectWithBodyStream() throws {
        var request = URLRequest(url: URL(string: "http://a.example.com:8080/x")!)
        request.httpMethod = "POST"
        request.httpBodyStream = InputStream(data: Data("body".utf8))
        request.setValue("4", forHTTPHeaderField: "Content-Length")
        let url = URL(string: "http://a.example.com:8080/y")!

        for code in [301, 302, 307, 308] {
            XCTAssertNil(ZitiUrlProtocol.redirectRequest(request, url, code), "\(code) can't send the body again")
        }
        let r303 = try XCTUnwrap(ZitiUrlProtocol.redirectRequest(request, url, 303))
        XCTAssertEqual(r303.httpMethod, "GET")
        XCTAssertNil(r303.httpBodyStream)
        XCTAssertNil(r303.value(forHTTPHeaderField: "Content-Length"))
    }

    func testStartLoadingAfterServiceRemovedFailsRequest() throws {
        let svc = try urlService("svc", "http", "a.example.com", 8080)
        add(svc)

        let request = URLRequest(url: URL(string: "http://a.example.com:8080/x")!)
        XCTAssertTrue(ZitiUrlProtocol.canInit(with: request))

        // the service is removed after canInit() but before the loop runs the queued request
        let client = TestClient()
        let zup = ZitiUrlProtocol(request: request, cachedResponse: nil, client: client)
        zup.startLoading()
        ZitiUrlProtocol.removeService(svc)
        runLoopOnce()

        XCTAssertNil(zup.req)
        XCTAssertTrue(zup.finished)
        runClientThread()
        XCTAssertEqual((client.error as NSError?)?.code, Ziti.ZITI_SERVICE_UNAVAILABLE)
    }

    // MARK: - addOrUpdateService

    func testChangedServiceRemovesInterceptsNotInNewConfig() throws {
        add(try urlService("svc", "http", "a.example.com", 8080))
        let old = try XCTUnwrap(ZitiUrlProtocol.intercepts["http://a.example.com:8080"])

        add(try urlService("svc", "http", "b.example.com", 8080))

        XCTAssertNil(ZitiUrlProtocol.intercepts["http://a.example.com:8080"], "intercept from the old config should be removed")
        XCTAssertTrue(isClosing(old))
        XCTAssertEqual(ZitiUrlProtocol.intercepts["http://b.example.com:8080"]?.name, "svc")
        XCTAssertEqual(ZitiUrlProtocol.intercepts.count, 1)
    }

    func testChangedServiceFromInterceptToUrlConfigRemovesOtherScheme() throws {
        add(try interceptService("svc", "h.example.com", 8443))
        let oldHttp = try XCTUnwrap(ZitiUrlProtocol.intercepts["http://h.example.com:8443"])
        let oldHttps = try XCTUnwrap(ZitiUrlProtocol.intercepts["https://h.example.com:8443"])

        add(try urlService("svc", "https", "h.example.com", 8443))

        XCTAssertNil(ZitiUrlProtocol.intercepts["http://h.example.com:8443"], "http intercept is not in the new config")
        XCTAssertTrue(isClosing(oldHttp))
        XCTAssertTrue(isClosing(oldHttps))
        let https = try XCTUnwrap(ZitiUrlProtocol.intercepts["https://h.example.com:8443"])
        XCTAssertFalse(isClosing(https))
        XCTAssertEqual(ZitiUrlProtocol.intercepts.count, 1)
    }

    func testChangedServiceDoesNotRemoveOtherServices() throws {
        add(try urlService("svcA", "http", "a.example.com", 8080))
        add(try urlService("svcB", "http", "b.example.com", 8080))
        let b = try XCTUnwrap(ZitiUrlProtocol.intercepts["http://b.example.com:8080"])

        add(try urlService("svcA", "http", "c.example.com", 8080))

        XCTAssertTrue(ZitiUrlProtocol.intercepts["http://b.example.com:8080"] === b)
        XCTAssertFalse(isClosing(b))
        XCTAssertEqual(ZitiUrlProtocol.intercepts.count, 2)
    }

    // MARK: - request body (issue #354)

    /// Issue #354: the body buffer handed to tlsuv_http_req_data() was freed right away, but tlsuv queues the
    /// pointer and writes it later, so the request went out with the right length and the wrong bytes.
    func testHttpBodyIsQueuedIntact() throws {
        let body = testBytes(67, step: 1)
        var request = URLRequest(url: URL(string: "http://a.example.com:8080/x")!)
        request.httpMethod = "POST"
        request.httpBody = body

        let chunks = try queueBody(request)

        XCTAssertEqual(chunks.count, 1)
        XCTAssertEqual(chunks.first?.data, body, "queued body must still hold the request bytes when tlsuv writes it")
        XCTAssertEqual(chunks.first?.hasCallback, true, "queued body must be released by tlsuv's write callback, not before")
        XCTAssertEqual(chunks.first?.rc, 0)
    }

    func testHttpBodyStreamIsQueuedIntact() throws {
        let body = testBytes(67, step: 7)
        let (result, zup) = try streamBody(streamRequest(InputStream(data: body), contentLength: body.count))

        XCTAssertEqual(result.body, body)
        XCTAssertEqual(result.chunks, 1)
        XCTAssertNil(result.respCode)
        XCTAssertNil(zup.bodyError)
    }

    /// a large stream body is sent whole, a chunk at a time, without queuing more than a few chunks to tlsuv
    func testLargeHttpBodyStreamIsStreamedInChunks() throws {
        let body = testBytes(1024 * 1024 + 123, step: 31)
        let (result, zup) = try streamBody(streamRequest(InputStream(data: body), contentLength: body.count))

        XCTAssertEqual(result.body, body)
        XCTAssertEqual(result.chunks, (body.count + BodyStreamer.chunkSize - 1) / BodyStreamer.chunkSize)
        XCTAssertLessThanOrEqual(result.maxInFlight, BodyStreamer.maxInFlight,
                                 "the body must not be queued to tlsuv faster than it is written")
        XCTAssertNil(result.respCode)
        XCTAssertNil(zup.bodyError)
    }

    /// bytes past Content-Length are not sent
    func testLongHttpBodyStreamSendsContentLength() throws {
        let body = testBytes(100, step: 1)
        let (result, zup) = try streamBody(streamRequest(InputStream(data: body), contentLength: 60))

        XCTAssertEqual(result.body, body.prefix(60))
        XCTAssertNil(result.respCode)
        XCTAssertNil(zup.bodyError)
    }

    /// a stream that ends before Content-Length bytes cancels the request rather than leaving it short
    func testShortHttpBodyStreamFailsRequest() throws {
        let (result, zup) = try streamBody(streamRequest(InputStream(data: Data(repeating: 7, count: 10)),
                                                         contentLength: 20))

        XCTAssertEqual(result.respCode, Int32(UV_ECANCELED.rawValue))
        XCTAssertNotNil(zup.bodyError)
    }

    /// a stream that fails to read cancels the request rather than sending what was read so far
    func testFailedHttpBodyStreamFailsRequest() throws {
        let stream = try XCTUnwrap(InputStream(url: URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString)")))
        let (result, zup) = try streamBody(streamRequest(stream, contentLength: 20))

        XCTAssertEqual(result.chunks, 0)
        XCTAssertEqual(result.respCode, Int32(UV_ECANCELED.rawValue))
        XCTAssertNotNil(zup.bodyError)
    }

    /// tlsuv refusing a chunk before the response arrives would leave the request short, so it is cancelled
    func testRejectedHttpBodyStreamChunkFailsRequest() throws {
        let body = Data(repeating: 3, count: BodyStreamer.chunkSize * 3)
        let (result, zup) = try streamBody(streamRequest(InputStream(data: body), contentLength: body.count),
                                           rejectChunk: 1)

        XCTAssertEqual(result.chunks, 1)
        XCTAssertEqual(result.respCode, Int32(UV_ECANCELED.rawValue))
        XCTAssertNotNil(zup.bodyError)
    }

    /// tlsuv refusing a chunk because the server already answered must not cancel that answer
    func testHttpBodyStreamStopsWhenResponseArrivesEarly() throws {
        let body = Data(repeating: 3, count: BodyStreamer.chunkSize * 3)
        let (result, zup) = try streamBody(streamRequest(InputStream(data: body), contentLength: body.count),
                                           rejectChunk: 1, respondedFirst: true)

        XCTAssertEqual(result.chunks, 1)
        XCTAssertNil(result.respCode, "the request must not be cancelled")
        XCTAssertNil(zup.bodyError)
        XCTAssertTrue(result.streamerReleased)
    }

    /// stopping a request (as stopLoading() does) stops reading the stream and cancels the half-sent request
    func testStoppedHttpBodyStreamCancelsRequest() throws {
        let body = Data(repeating: 5, count: BodyStreamer.chunkSize * 8)
        let (result, zup) = try streamBody(streamRequest(InputStream(data: body), contentLength: body.count),
                                           stopAfterChunks: 1)

        XCTAssertLessThanOrEqual(result.chunks, 1 + BodyStreamer.maxInFlight)
        XCTAssertEqual(result.respCode, Int32(UV_ECANCELED.rawValue))
        XCTAssertNil(zup.bodyError, "the client stopped the request, it isn't a body error")
        XCTAssertTrue(result.streamerReleased)
    }

    /// once the request is finished (and freed by tlsuv) the rest of the stream is not queued
    func testHttpBodyStreamStopsWhenRequestFinished() throws {
        let body = Data(repeating: 1, count: BodyStreamer.chunkSize * 4)
        let (result, _) = try streamBody(streamRequest(InputStream(data: body), contentLength: body.count),
                                         finishAfterChunks: 1)

        XCTAssertLessThan(result.body.count, body.count)
        XCTAssertLessThanOrEqual(result.chunks, BodyStreamer.maxInFlight)
    }

    /// tlsuv refuses a body for GET without taking the buffer, so ZitiIntercept frees it. the request is still created
    func testBodyOnGetIsRejectedByTlsuv() throws {
        var request = URLRequest(url: URL(string: "http://a.example.com:8080/x")!)
        request.httpMethod = "GET"
        request.httpBody = Data("ignored".utf8)

        let chunks = try queueBody(request)

        XCTAssertEqual(chunks.count, 1)
        XCTAssertNotEqual(chunks.first?.rc, 0)
    }

    /// creates the request on an intercept without running the loop, so it stays queued and never dials.
    /// returns what was handed to tlsuv_http_req_data(), read after the request was created.
    private func queueBody(_ request:URLRequest) throws -> [QueuedChunk] {
        add(try urlService("svc", "http", "a.example.com", 8080))
        let intercept = try XCTUnwrap(ZitiUrlProtocol.intercepts["http://a.example.com:8080"])

        var calls:[(ptr:UnsafePointer<CChar>?, len:Int, hasCallback:Bool, rc:Int32)] = []
        intercept.reqData = { req, ptr, len, cb in
            let rc = tlsuv_http_req_data(req, ptr, len, cb)
            calls.append((ptr, len, cb != nil, rc))
            return rc
        }

        let zup = ZitiUrlProtocol(request: request, cachedResponse: nil, client: nil)
        _ = try XCTUnwrap(intercept.createRequest(zup, "/x", { _, _ in }, { _, _, _ in },
                                                  Unmanaged.passUnretained(zup).toOpaque()))

        // reuse any memory freed while creating the request, so a dangling body pointer no longer holds the body
        let len = request.httpBody?.count ?? 0
        let churn = (0..<256).map { _ -> UnsafeMutableRawPointer in
            let p = malloc(max(len, 1))!
            memset(p, 0xa5, len)
            return p
        }
        defer { churn.forEach { free($0) } }

        // only read bodies tlsuv accepted. a rejected one has been freed, as it should be
        return calls.map { c in
            QueuedChunk(data: c.rc == 0 ? c.ptr.map { Data(bytes: $0, count: c.len) } : nil,
                        hasCallback: c.hasCallback, rc: c.rc)
        }
    }
}

extension ZitiUrlProtocolTests {
    /// `count` bytes of a repeating pattern: byte i is (i * step) & 0xff.
    /// written out with explicit types, since the inline closure took the CI compiler too long to type-check
    fileprivate func testBytes(_ count:Int, step:Int) -> Data {
        var data = Data(count: count)
        for i in 0..<count {
            let v:Int = (i * step) & 0xff
            data[i] = UInt8(v)
        }
        return data
    }

    private func streamRequest(_ stream:InputStream, contentLength:Int) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://a.example.com:8080/x")!)
        request.httpMethod = "POST"
        request.httpBodyStream = stream
        request.setValue("\(contentLength)", forHTTPHeaderField: "Content-Length")
        return request
    }

    /// creates a request with a stream body and plays both the uv loop and tlsuv for it: runs what the streamer
    /// posts to the loop, and "writes" each chunk handed to tlsuv_http_req_data() by reading it and calling it back.
    /// the request itself stays queued in tlsuv and never dials.
    ///
    /// - Parameter finishAfterChunks: mark the request finished once this many chunks have been written,
    ///   as if the response arrived and tlsuv freed the request
    /// - Parameter rejectChunk: tlsuv refuses the chunk with this (0-based) index, as if the request couldn't take more body
    /// - Parameter respondedFirst: with `rejectChunk`, refuse it because the response already arrived
    /// - Parameter stopAfterChunks: stop sending once this many chunks have been written, as stopLoading() does
    fileprivate func streamBody(_ request:URLRequest, finishAfterChunks:Int? = nil, rejectChunk:Int? = nil,
                                respondedFirst:Bool = false, stopAfterChunks:Int? = nil) throws
            -> (StreamResult, ZitiUrlProtocol) {
        add(try urlService("svc", "http", "a.example.com", 8080))
        let intercept = try XCTUnwrap(ZitiUrlProtocol.intercepts["http://a.example.com:8080"])

        let lock = NSLock()
        let posted = DispatchSemaphore(value: 0)
        var ops:[() -> Void] = []
        intercept.perform = { op in
            lock.lock(); ops.append(op); lock.unlock()
            posted.signal()
        }
        func nextOp() -> (() -> Void)? {
            lock.lock(); defer { lock.unlock() }
            return ops.isEmpty ? nil : ops.removeFirst()
        }

        typealias Chunk = (req:UnsafeMutablePointer<tlsuv_http_req_t>?, ptr:UnsafePointer<CChar>, len:Int, cb:tlsuv_http_body_cb?)
        var queued:[Chunk] = []
        var offered = 0
        intercept.reqData = { req, ptr, len, cb in
            defer { offered += 1 }
            if offered == rejectChunk {
                if respondedFirst { req?.pointee.state = headers_received }
                return Int32(UV_EINVAL.rawValue)
            }
            queued.append((req, ptr!, len, cb))
            return 0
        }

        StreamRespRecorder.code = nil
        var result = StreamResult()
        let zup = ZitiUrlProtocol(request: request, cachedResponse: nil, client: nil)
        let req = try XCTUnwrap(intercept.createRequest(zup, "/x", { resp, _ in StreamRespRecorder.code = resp?.pointee.code },
                                                        { _, _, _ in }, Unmanaged.passUnretained(zup).toOpaque()))

        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            result.maxInFlight = max(result.maxInFlight, queued.count)
            if let op = nextOp() {
                op()
            } else if !queued.isEmpty {
                // give a read in progress the chance to queue more first, as a slow connection would
                if posted.wait(timeout: .now() + 0.01) == .success { continue }

                // write the oldest chunk: it must still hold its bytes until it's called back
                let c = queued.removeFirst()
                result.body.append(Data(bytes: c.ptr, count: c.len))
                result.chunks += 1
                if let n = finishAfterChunks, result.chunks >= n { zup.finished = true }
                c.cb?(c.req, UnsafeMutablePointer(mutating: c.ptr), 0)
                if let n = stopAfterChunks, result.chunks == n { zup.bodyStreamer?.cancel() }
            } else if StreamRespRecorder.code != nil || zup.finished || zup.bodyStreamer == nil
                        || result.body.count == Int(request.value(forHTTPHeaderField: "Content-Length")!)! {
                // done, but let the streamer settle: anything it posts now must not queue more
                if posted.wait(timeout: .now() + 0.1) == .timedOut { break }
            } else if posted.wait(timeout: .now() + 5) == .timedOut {
                XCTFail("streamer stalled")
                break
            }
        }
        result.respCode = StreamRespRecorder.code
        result.streamerReleased = zup.bodyStreamer == nil

        // a request still queued in tlsuv is failed when the intercept closes, which expects it as it was
        if respondedFirst && StreamRespRecorder.code == nil { req.pointee.state = created }

        // tlsuv calls back any chunk it still holds when the request ends
        queued.forEach { $0.cb?($0.req, UnsafeMutablePointer(mutating: $0.ptr), Int(UV_ECANCELED.rawValue)) }
        return (result, zup)
    }
}

fileprivate struct StreamResult {
    var body = Data()
    var chunks = 0
    var maxInFlight = 0
    var respCode:Int32?
    var streamerReleased = false
}

/// the response callback is a C function pointer, so it records here
private enum StreamRespRecorder {
    static var code:Int32?
}

private struct QueuedChunk {
    let data:Data?
    let hasCallback:Bool
    let rc:Int32
}

/// records the error reported to the client
private class TestClient: NSObject, URLProtocolClient {
    var error:Error?

    func urlProtocol(_ protocol: URLProtocol, didFailWithError error: Error) { self.error = error }
    func urlProtocol(_ protocol: URLProtocol, wasRedirectedTo request: URLRequest, redirectResponse: URLResponse) {}
    func urlProtocol(_ protocol: URLProtocol, cachedResponseIsValid cachedResponse: CachedURLResponse) {}
    func urlProtocol(_ protocol: URLProtocol, didReceive response: URLResponse, cacheStoragePolicy policy: URLCache.StoragePolicy) {}
    func urlProtocol(_ protocol: URLProtocol, didLoad data: Data) {}
    func urlProtocolDidFinishLoading(_ protocol: URLProtocol) {}
    func urlProtocol(_ protocol: URLProtocol, didReceive challenge: URLAuthenticationChallenge) {}
    func urlProtocol(_ protocol: URLProtocol, didCancel challenge: URLAuthenticationChallenge) {}
}
