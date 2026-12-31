import Foundation

// What goes over the connection, both ways: one byte of type, four of length
// (big-endian), then the payload.
//
//   screen → viewer
//     1 config   JSON {codec, width, height, paste}: before every keyframe;
//                paste: the viewer may send {"t":"paste"} input
//     2 frame    1 byte flags (1 = keyframe), 8 bytes pts in µs, H.264 Annex B
//     3 error    JSON {message}: why there is no picture
//     6 desk     JSON, from the phone's desktop only (Desk.swift); the first,
//                {t:"hello"}, says it is the one talking
//   viewer → screen
//     10 input     JSON, see Input.swift
//     11 keyframe  empty: the viewer has lost its place
//     12 settings  JSON {line?, width?, height?}: line "lan" (the Mac's
//                  own network: its pixels, 60 frames a second, 12 Mbit/s),
//                  "wan" (across the internet or a TURN relay: its pixels,
//                  3 Mbit/s), or "narrow" (round by the Loom, and the
//                  default: a pixel a point, 1.5 Mbit/s), see Capture.Line;
//                  `narrow: false` from viewers before it means "lan";
//                  width and height, the viewer's pixels, which a virtual
//                  display (lid shut) is laid out at 1.5 a point; to the
//                  phone's desktop, the points of its display
//     15 phone     empty: this viewer wants the phone's desktop, a process
//                  of its own; the connection is passed on to it
//     16 ask       JSON, to the phone's desktop
enum Wire {
    static let config: UInt8 = 1
    static let frame: UInt8 = 2
    static let error: UInt8 = 3
    static let desk: UInt8 = 6
    static let input: UInt8 = 10
    static let keyframe: UInt8 = 11
    static let settings: UInt8 = 12
    static let phone: UInt8 = 15
    static let ask: UInt8 = 16

    // A viewer sends a few hundred bytes at a time, or a pasted text; anything
    // near this is not one.
    static let maxIncoming = 4 << 20

    static func message(_ type: UInt8, _ payload: Data) -> Data {
        var out = Data(capacity: 5 + payload.count)
        out.append(type)
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    static func json(_ type: UInt8, _ object: [String: Any]) -> Data {
        message(type, (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
    }
}
