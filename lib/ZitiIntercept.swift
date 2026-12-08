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
import Foundation
import CZitiPrivate

class ZitiIntercept : NSObject, ZitiUnretained {
    private let log = ZitiLog(ZitiIntercept.self)
    
    let name:String
    let urlStr:String
    var clt = tlsuv_http_t()
    var zs = tlsuv_src_t()
    var hdrs:[String:String]? = nil

    // queues request body data. replaceable so tests can observe what is handed to tlsuv
    var reqData:(UnsafeMutablePointer<tlsuv_http_req_t>?, UnsafePointer<CChar>?, Int, tlsuv_http_body_cb?) -> Int32 = {
        tlsuv_http_req_data($0, $1, $2, $3)
    }

    // runs an operation on the uv loop. replaceable so tests can run the loop's side of a streamed body themselves
    var perform:(@escaping () -> Void) -> Void

    static var releasePending:[ZitiIntercept] = []

    // the methods tlsuv_http_req_data() accepts a body for
    static let bodyMethods:Set<String> = ["POST", "PUT", "PATCH", "DELETE"]

    /// Returns an error if the request has a body that can't be sent with its method.
    ///
    /// tlsuv refuses a body for other methods, but the caller's Content-Length header would still go out,
    /// and the server would wait for a body that never comes. Fail the request instead.
    static func unsupportedBodyError(_ request:URLRequest) -> Error? {
        // a stream counts unless Content-Length says it's empty
        let streamLen = request.value(forHTTPHeaderField: "Content-Length").flatMap { Int($0) }
        let hasBody = !(request.httpBody?.isEmpty ?? true) || (request.httpBodyStream != nil && streamLen != 0)
        let method = request.httpMethod ?? "GET"
        guard hasBody, !bodyMethods.contains(method) else { return nil }
        return ZitiError("request body not supported for \(method) requests")
    }

    init(_ ziti:Ziti, _ name:String, _ urlStr:String, _ idleTime:Int) {
        self.name = name
        self.urlStr = urlStr
        ziti_src_init(ziti.loop, &zs, name.cString(using: .utf8), ziti.ztx)
        tlsuv_http_init_with_src(ziti.loop, &clt, urlStr.cString(using: .utf8), &zs)
        tlsuv_http_idle_keepalive(&clt, idleTime)
        perform = { [weak ziti] op in ziti?.perform(op) }

        super.init()
        
        clt.data = self.toVoidPtr()
    }
    
    static private let on_http_close:tlsuv_http_close_cb = { h in
        guard let ctx = h?.pointee.data, let mySelf = zitiUnretained(ZitiIntercept.self, ctx) else {
            return
        }
        releasePending = releasePending.filter { $0 != mySelf }
    }
    
    func close() {
        ZitiIntercept.releasePending.append(self)
        tlsuv_http_close(&clt, ZitiIntercept.on_http_close)
    }
    
    func createRequest(_ zup:ZitiUrlProtocol, _ urlPath:String,
                       _ on_resp:@escaping tlsuv_http_resp_cb,
                       _ on_body:@escaping tlsuv_http_body_cb,
                       _ ctx:UnsafeMutableRawPointer) -> UnsafeMutablePointer<tlsuv_http_req_t>? {
        
        var req:UnsafeMutablePointer<tlsuv_http_req_t>? = nil
        
        let method = zup.request.httpMethod ?? "GET"
        req = tlsuv_http_req(&clt, method, urlPath.cString(using: .utf8), on_resp, ctx)
        req?.pointee.resp.body_cb = on_body
        
        if req != nil {
            // Add request headers
            zup.request.allHTTPHeaderFields?.forEach { h in
                tlsuv_http_req_header(req,
                                   h.key.cString(using: .utf8),
                                   h.value.cString(using: .utf8))
            }
            
            // add any headers specified via service config
            if let hdrs = hdrs {
                hdrs.forEach { hdr in
                    tlsuv_http_req_header(req, hdr.key, hdr.value)
                }
            }
            
            // if no User-Agent add it
            if zup.request.value(forHTTPHeaderField: "User-Agent") == nil {
                var zv = "unknown-@unknown"
                if let nfv = ziti_get_version()?.pointee {
                    zv = "\(String(cString: nfv.version))-@\(String(cString: nfv.revision))"
                }
                tlsuv_http_req_header(req,
                                   "User-Agent".cString(using: .utf8),
                                   "\(ZitiUrlProtocol.self); ziti-sdk-c/\(zv)".cString(using: .utf8))
            }
            
            // if no Accept, add it
            if zup.request.value(forHTTPHeaderField: "Accept") == nil {
                tlsuv_http_req_header(req,
                                   "Accept".cString(using: .utf8),
                                   "*/*".cString(using: .utf8))
            }
            
            // Add body
            if let body = zup.request.httpBody {
                sendBody(req, body)
            } else if let stream = zup.request.httpBodyStream, let req = req {
                if let clv = zup.request.value(forHTTPHeaderField: "Content-Length"), let contentLen = Int(clv) {
                    // send the stream as it is read, so a large body is never held in memory whole
                    if contentLen > 0 {
                        let streamer = BodyStreamer(self, zup, req, stream, contentLen)
                        zup.bodyStreamer = streamer
                        streamer.start()
                    }
                } else {
                    // TODO: Transfer-Encoding:chunked
                    let encoding = zup.request.value(forHTTPHeaderField: "Transfer-Encoding") ?? ""
                    log.error("Content-Length required, \(encoding) encoding not yet supported :(")
                }
            }
        }
        return req
    }

    func cancel(_ req:UnsafeMutablePointer<tlsuv_http_req_t>) {
        tlsuv_http_req_cancel(&clt, req)
    }

    // tlsuv_http_req_data() queues the caller's buffer without copying it, and
    // invokes the callback once the chunk has been written (or the request fails).
    // Hand it a heap copy of the body and free that copy in the callback.
    static private let on_req_body_done:tlsuv_http_body_cb = { _, chunk, _ in
        chunk?.deallocate()
    }

    private func sendBody(_ req:UnsafeMutablePointer<tlsuv_http_req_t>?, _ body:Data) {
        guard body.count > 0 else { return }
        let ptr = UnsafeMutablePointer<Int8>.allocate(capacity: body.count)
        body.withUnsafeBytes { raw in
            ptr.initialize(from: raw.bindMemory(to: Int8.self).baseAddress!, count: body.count)
        }
        let rc = reqData(req, ptr, body.count, ZitiIntercept.on_req_body_done)
        if rc != 0 {
            // tlsuv did not take ownership of the chunk
            log.error("failed to send request body: \(rc)")
            ptr.deallocate()
        }
    }
}

/// Sends an `httpBodyStream` to tlsuv as it is read, so the body is never held in memory whole.
///
/// The stream is read on a background queue, since a read blocks until data arrives. Each read goes into
/// its own buffer, which is handed to tlsuv and freed once it has been written. At most `maxInFlight`
/// chunks are queued to tlsuv at once, and the next read starts only when a queued chunk has been written.
///
/// If the stream fails or ends before Content-Length bytes, the request is cancelled and fails with that error,
/// rather than sending fewer bytes than the headers promise. Bytes past Content-Length are not read.
///
/// Except for the reads, everything runs on the uv loop. The streamer is kept alive by the work it has
/// queued: a read in progress, or a chunk tlsuv hasn't written yet.
final class BodyStreamer {
    private static let log = ZitiLog(BodyStreamer.self)
    static let chunkSize = 64 * 1024
    static let maxInFlight = 2

    // the streamer that queued each chunk tlsuv hasn't called back for yet, by chunk address
    private static var pending:[UnsafeRawPointer:BodyStreamer] = [:]

    private enum ReadResult {
        case data(UnsafeMutablePointer<CChar>, Int)
        case eof
        case error(String)
    }

    private let intercept:ZitiIntercept
    private weak var zup:ZitiUrlProtocol?
    private let req:UnsafeMutablePointer<tlsuv_http_req_t>
    private let stream:InputStream
    private let contentLen:Int
    private let queue = DispatchQueue(label: "io.openziti.url.body-stream")

    private var queued = 0      // bytes handed to tlsuv
    private var inFlight = 0    // chunks handed to tlsuv and not yet called back
    private var reading = false
    private var done = false

    init(_ intercept:ZitiIntercept, _ zup:ZitiUrlProtocol, _ req:UnsafeMutablePointer<tlsuv_http_req_t>,
         _ stream:InputStream, _ contentLen:Int) {
        self.intercept = intercept
        self.zup = zup
        self.req = req
        self.stream = stream
        self.contentLen = contentLen
    }

    func start() {
        queue.async { self.stream.open() }
        pump()
    }

    // starts the next read, if there is room for another chunk
    private func pump() {
        guard !done, !reading, inFlight < BodyStreamer.maxInFlight, queued < contentLen else { return }
        reading = true
        let want = min(BodyStreamer.chunkSize, contentLen - queued)
        queue.async {
            let buf = UnsafeMutablePointer<CChar>.allocate(capacity: want)
            let n = buf.withMemoryRebound(to: UInt8.self, capacity: want) {
                self.stream.read($0, maxLength: want)
            }
            let result:ReadResult
            if n > 0 {
                result = .data(buf, n)
            } else {
                buf.deallocate()
                result = n == 0 ? .eof : .error(self.stream.streamError.map { "\($0)" } ?? "unknown error")
            }
            self.intercept.perform { self.deliver(result) }
        }
    }

    private func deliver(_ result:ReadResult) {
        reading = false

        // once the request is finished tlsuv has freed it, so nothing more can be queued
        guard !done, let zup = zup, !zup.finished else {
            if case .data(let buf, _) = result { buf.deallocate() }
            finish()
            return
        }

        switch result {
        case .data(let buf, let n):
            BodyStreamer.pending[UnsafeRawPointer(buf)] = self
            inFlight += 1
            queued += n
            let rc = intercept.reqData(req, buf, n, BodyStreamer.on_chunk_done)
            if rc != 0 {
                BodyStreamer.pending.removeValue(forKey: UnsafeRawPointer(buf))
                inFlight -= 1
                buf.deallocate()
                if req.pointee.state.rawValue >= headers_received.rawValue {
                    // the server answered before it had the whole body. let that response through
                    BodyStreamer.log.info("response arrived before the request body was sent, \(queued - n) of \(contentLen) bytes sent")
                    finish()
                } else {
                    // anything else would leave the request short of Content-Length
                    fail(zup, "failed to send request body: \(rc)")
                }
            } else if queued == contentLen {
                finish()
            } else {
                pump()
            }
        case .eof:
            fail(zup, "request body stream ended after \(queued) of \(contentLen) bytes (Content-Length)")
        case .error(let err):
            fail(zup, "error reading request body stream: \(err)")
        }
    }

    private func fail(_ zup:ZitiUrlProtocol, _ msg:String) {
        BodyStreamer.log.error(msg)
        finish()
        zup.bodyError = ZitiError(msg)
        // calls back the chunks tlsuv still holds, and fails the request with bodyError
        intercept.cancel(req)
    }

    /// Stops sending, and cancels the request if the body isn't all queued yet. Runs on the uv loop.
    func cancel() {
        guard !done, let zup = zup, !zup.finished else { return }
        BodyStreamer.log.info("request stopped with \(queued) of \(contentLen) body bytes sent")
        finish()
        intercept.cancel(req)
    }

    private func finish() {
        guard !done else { return }
        done = true
        queue.async { self.stream.close() }
    }

    private func chunkDone(_ status:Int) {
        inFlight -= 1
        if status < 0 {
            finish() // the request failed, tlsuv reports that
        } else {
            pump()
        }
    }

    static private let on_chunk_done:tlsuv_http_body_cb = { _, chunk, status in
        guard let chunk = chunk else { return }
        let streamer = pending.removeValue(forKey: UnsafeRawPointer(chunk))
        chunk.deallocate()
        streamer?.chunkDone(status)
    }
}
