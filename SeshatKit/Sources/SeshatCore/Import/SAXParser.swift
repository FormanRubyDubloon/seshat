import Foundation
import libxml2

/// Attributes of one element as libxml2 hands them over: five pointers per attribute
/// (local name, prefix, URI, value start, value end). Values are already unescaped.
struct SAXAttributes {
    let count: Int
    let base: UnsafeMutablePointer<UnsafePointer<xmlChar>?>?

    @inline(__always) func name(_ i: Int) -> UnsafePointer<UInt8> { base![i * 5]! }
    @inline(__always) func value(_ i: Int) -> (UnsafePointer<UInt8>, Int) {
        let start = base![i * 5 + 3]!
        let end = base![i * 5 + 4]!
        return (start, end - start)
    }
    func string(_ i: Int) -> String {
        let (p, n) = value(i)
        return String(decoding: UnsafeBufferPointer(start: p, count: n), as: UTF8.self)
    }
    func nameString(_ i: Int) -> String { String(cString: name(i)) }

    /// The value of the attribute with this name, if present.
    func string(named: UnsafePointer<CChar>) -> String? {
        for i in 0..<count where strcmp(UnsafeRawPointer(name(i)).assumingMemoryBound(to: CChar.self), named) == 0 {
            return string(i)
        }
        return nil
    }
}

protocol SAXHandler: AnyObject {
    func startElement(_ name: UnsafePointer<UInt8>, _ attributes: SAXAttributes)
    func endElement(_ name: UnsafePointer<UInt8>)
    func characters(_ bytes: UnsafePointer<UInt8>, _ count: Int)
}

/// A streaming libxml2 parser fed one chunk at a time, so a file of any size is never held whole.
final class SAXPushParser {
    unowned let handler: SAXHandler
    private var ctxt: xmlParserCtxtPtr?
    private(set) var errorCount = 0
    private(set) var firstError: String?

    init(handler: SAXHandler, wantsCharacters: Bool = false) {
        self.handler = handler
        var sax = xmlSAXHandler()
        sax.initialized = UInt32(XML_SAX2_MAGIC)
        sax.startElementNs = { ctx, localname, _, _, _, _, nbAttributes, _, attributes in
            let parser = Unmanaged<SAXPushParser>.fromOpaque(ctx!).takeUnretainedValue()
            parser.handler.startElement(localname!, SAXAttributes(count: Int(nbAttributes), base: attributes))
        }
        sax.endElementNs = { ctx, localname, _, _ in
            let parser = Unmanaged<SAXPushParser>.fromOpaque(ctx!).takeUnretainedValue()
            parser.handler.endElement(localname!)
        }
        if wantsCharacters {
            sax.characters = { ctx, ch, len in
                let parser = Unmanaged<SAXPushParser>.fromOpaque(ctx!).takeUnretainedValue()
                parser.handler.characters(ch!, Int(len))
            }
        }
        sax.serror = { ctx, error in
            guard let ctx, let error else { return }
            let parser = Unmanaged<SAXPushParser>.fromOpaque(ctx).takeUnretainedValue()
            parser.errorCount += 1
            if parser.firstError == nil, let message = error.pointee.message {
                parser.firstError = String(cString: message).trimmingCharacters(in: .whitespacesAndNewlines)
                    + " (line \(error.pointee.line))"
            }
        }
        let me = Unmanaged.passUnretained(self).toOpaque()
        ctxt = xmlCreatePushParserCtxt(&sax, me, nil, 0, nil)
        // HUGE: no limits on text node size or depth; NONET: never fetch the DTD; RECOVER: keep going
        // past a malformed spot (some iOS versions wrote a broken DTD) and count it.
        xmlCtxtUseOptions(ctxt, Int32(XML_PARSE_HUGE.rawValue | XML_PARSE_NONET.rawValue | XML_PARSE_RECOVER.rawValue))
    }

    deinit {
        if let ctxt {
            xmlFreeDoc(ctxt.pointee.myDoc)
            xmlFreeParserCtxt(ctxt)
        }
    }

    func feed(_ bytes: UnsafeRawBufferPointer) {
        guard let ctxt, let base = bytes.baseAddress, bytes.count > 0 else { return }
        var offset = 0
        // xmlParseChunk takes an Int32 length.
        while offset < bytes.count {
            let n = min(bytes.count - offset, 1 << 24)
            xmlParseChunk(ctxt, base.advanced(by: offset).assumingMemoryBound(to: CChar.self), Int32(n), 0)
            offset += n
        }
    }

    func feed(_ data: Data) {
        data.withUnsafeBytes { feed($0) }
    }

    func finish() {
        guard let ctxt else { return }
        xmlParseChunk(ctxt, nil, 0, 1)
    }

    /// Whether the document stopped being well formed at some point.
    var hadFatalError: Bool { ctxt.map { $0.pointee.wellFormed == 0 } ?? true }
}

/// C-string constants for comparing element and attribute names without allocation.
enum XMLName {
    static func make(_ s: String) -> UnsafePointer<CChar> { UnsafePointer(strdup(s)!) }

    @inline(__always)
    static func eq(_ a: UnsafePointer<UInt8>, _ b: UnsafePointer<CChar>) -> Bool {
        strcmp(UnsafeRawPointer(a).assumingMemoryBound(to: CChar.self), b) == 0
    }
}
