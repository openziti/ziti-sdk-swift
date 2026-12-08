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

    static var releasePending:[ZitiIntercept] = []

    init(_ ziti:Ziti, _ name:String, _ urlStr:String, _ idleTime:Int) {
        self.name = name
        self.urlStr = urlStr
        ziti_src_init(ziti.loop, &zs, name.cString(using: .utf8), ziti.ztx)
        tlsuv_http_init_with_src(ziti.loop, &clt, urlStr.cString(using: .utf8), &zs)
        tlsuv_http_idle_keepalive(&clt, idleTime)
        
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
            if zup.request.allHTTPHeaderFields?["User-Agent"] == nil {
                var zv = "unknown-@unknown"
                if let nfv = ziti_get_version()?.pointee {
                    zv = "\(String(cString: nfv.version))-@\(String(cString: nfv.revision))"
                }
                tlsuv_http_req_header(req,
                                   "User-Agent".cString(using: .utf8),
                                   "\(ZitiUrlProtocol.self); ziti-sdk-c/\(zv)".cString(using: .utf8))
            }
            
            // if no Accept, add it
            if zup.request.allHTTPHeaderFields?["Accept"] == nil {
                tlsuv_http_req_header(req,
                                   "Accept".cString(using: .utf8),
                                   "*/*".cString(using: .utf8))
            }
            
            // Add body
            if let body = zup.request.httpBody {
                sendBody(req, body)
            } else if let stream = zup.request.httpBodyStream {
                if let clv = zup.request.allHTTPHeaderFields?["Content-Length"], let contentLen = Int(clv) {
                    var body = Data()
                    let bufSize = max(1, min(contentLen, 64 * 1024))
                    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
                    defer { buf.deallocate() }
                    stream.open()
                    while stream.hasBytesAvailable {
                        let n = stream.read(buf, maxLength: bufSize)
                        if n <= 0 { break }
                        body.append(buf, count: n)
                    }
                    if let err = stream.streamError {
                        log.error("error reading request body stream: \(err)")
                    }
                    stream.close()
                    sendBody(req, body)
                } else {
                    // TODO: Transfer-Encoding:chunked
                    let encoding = zup.request.allHTTPHeaderFields?["Transfer-Encoding"] ?? ""
                    log.error("Content-Length required, \(encoding) encoding not yet supported :(")
                }
            }
        }
        return req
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
