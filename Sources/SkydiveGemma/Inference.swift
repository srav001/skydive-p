import CoreGraphics
import Darwin
import Foundation

/// Local, one-parent/one-child protocol. No listener, file, public service,
/// shell, or command-line payload. Only bounded data crosses the two pipes.
package enum Inquiry: Codable, Sendable {
    case prepare
    case loadWeights
    case prepareImages
    case select([GemmaOption], task: String, app: String)
    case locate(Data, label: String, alias: String? = nil)
    case highlightedRow(Data)
    case singleLabel(Data)
    case switches(Data)
    case answer(Data?, question: String, limit: Int, read: ScreenReading? = nil)
    case forget
}

package enum Reply: Codable, Sendable {
    case ready
    case preparingOCR
    case selection(GemmaDecision)
    case point(GemmaPoint?)
    case textBox(String, CGRect)
    case singleLabel(String?)
    case switches([String: Bool])
    case readValue(String)
    case answer(String)
    case failed(String)
}

package struct Messages: Sendable {
    let input: FileHandle
    let output: FileHandle
    private static let maxSize = 24 * 1024 * 1024
    private static let invalid = GemmaError("The local model stopped responding. Try again.")

    package init(input: FileHandle, output: FileHandle) throws {
        self.input = input
        self.output = output
        guard fcntl(output.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw Self.invalid }
    }

    package func send<Value: Encodable>(_ message: Value) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let payload = try encoder.encode(message)
        guard payload.count <= Self.maxSize else { throw Self.invalid }
        try withUnsafeBytes(of: UInt32(payload.count).bigEndian) { try output.write(contentsOf: Data($0)) }
        try output.write(contentsOf: payload)
    }

    package func receive<Value: Decodable>(_ type: Value.Type) throws -> Value? {
        func read(_ size: Int) throws -> Data {
            var data = Data()
            while data.count < size, let part = try input.read(upToCount: size - data.count), !part.isEmpty {
                data.append(part)
            }
            return data
        }
        let header = try read(4)
        if header.isEmpty { return nil }
        guard header.count == 4 else { throw Self.invalid }
        let size = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.bigEndian)
        guard size > 0, size <= Self.maxSize else { throw Self.invalid }
        let bytes = try read(size)
        guard bytes.count == size else { throw Self.invalid }
        return try PropertyListDecoder().decode(type, from: bytes)
    }
}
