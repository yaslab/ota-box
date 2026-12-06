import Foundation
import Logging
import NIOCore
import NIOPosix
import NIOSSL

struct SMTPError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

/// SMTP submission transport (docs/spec.md §4/§6.2): connects to the relay
/// on the submission port, upgrades with STARTTLS, authenticates with
/// AUTH PLAIN and delivers one message per connection. DKIM signing and
/// queueing are the relay's job; this client only speaks submission.
///
/// Security modes: "starttls" (default), "tls" (implicit TLS, port 465),
/// "none" (plaintext, for the local Mailpit in compose.dev.yaml).
struct SMTPTransport: MailTransport {
    let host: String
    let port: Int
    let username: String?
    let password: String?
    /// Envelope sender and From header address (bare address).
    let fromAddress: String
    /// From header value as configured (may be `Name <address>`).
    let fromHeader: String
    let security: String
    let logger: Logger

    /// Whether an address may be placed in an SMTP envelope or a message
    /// header. Recipient addresses originate from user records, so reject
    /// whitespace and control characters (CR/LF in particular) before an
    /// address can ever reach `RCPT TO` or the `To:` header raw.
    static func isValidAddress(_ address: String) -> Bool {
        !address.isEmpty
            && address.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
            && !address.contains(where: \.isWhitespace)
    }

    func send(_ mail: OutgoingMail) async throws {
        guard Self.isValidAddress(mail.recipient) else {
            throw SMTPError(message: "Invalid recipient address")
        }
        // The process-wide singleton group is shared by every send and is
        // deliberately never shut down, instead of creating (and tearing
        // down) a one-thread group per message.
        let group = MultiThreadedEventLoopGroup.singleton
        let sslContext = try NIOSSLContext(configuration: TLSConfiguration.makeClientConfiguration())
        let useImplicitTLS = security == "tls"
        let asyncChannel = try await ClientBootstrap(group: group)
            .connectTimeout(.seconds(15))
            .connect(host: host, port: port) { channel in
                channel.eventLoop.makeCompletedFuture {
                    if useImplicitTLS {
                        let handler = try NIOSSLClientHandler(context: sslContext, serverHostname: self.host)
                        try channel.pipeline.syncOperations.addHandler(handler)
                    }
                    return try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                }
            }

        var connection = SMTPConnection(channel: asyncChannel)
        do {
            try await connection.expectGreeting()
            let ehloName = fromAddress.split(separator: "@").last.map(String.init) ?? "localhost"
            try await connection.command("EHLO \(ehloName)", expect: 250)
            if security == "starttls" {
                try await connection.command("STARTTLS", expect: 220)
                let handler = try NIOSSLClientHandler(context: sslContext, serverHostname: host)
                try await asyncChannel.channel.pipeline.addHandler(handler, position: .first).get()
                try await connection.command("EHLO \(ehloName)", expect: 250)
            }
            if let username, let password {
                let credentials = Data("\0\(username)\0\(password)".utf8).base64EncodedString()
                try await connection.command("AUTH PLAIN \(credentials)", expect: 235)
            }
            try await connection.command("MAIL FROM:<\(fromAddress)>", expect: 250)
            try await connection.command("RCPT TO:<\(mail.recipient)>", expect: 250)
            try await connection.command("DATA", expect: 354)
            let message = Self.buildMessage(mail: mail, fromHeader: fromHeader, fromAddress: fromAddress, date: Date())
            try await connection.sendRaw(message + "\r\n.")
            try await connection.expectReply(250)
            try? await connection.command("QUIT", expect: 221)
        } catch {
            try? await asyncChannel.channel.close().get()
            throw error
        }
        try? await asyncChannel.channel.close().get()
    }

    /// Builds the RFC 5322 message: headers plus a base64 body. Non-ASCII
    /// subjects use an RFC 2047 encoded-word. Pure function, unit-tested.
    static func buildMessage(mail: OutgoingMail, fromHeader: String, fromAddress: String, date: Date) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        dateFormatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        let domain = fromAddress.split(separator: "@").last.map(String.init) ?? "localhost"
        let messageID = "<\(CryptoHelpers.randomToken(byteCount: 12))@\(domain)>"
        let subject = encodeHeader(mail.subject)
        let bodyBase64 = Data(mail.body.utf8).base64EncodedString()
        let wrappedBody = stride(from: 0, to: bodyBase64.count, by: 76)
            .map { index -> String in
                let start = bodyBase64.index(bodyBase64.startIndex, offsetBy: index)
                let end = bodyBase64.index(start, offsetBy: min(76, bodyBase64.count - index))
                return String(bodyBase64[start..<end])
            }
            .joined(separator: "\r\n")
        let headers = [
            "From: \(fromHeader)",
            "To: \(mail.recipient)",
            "Subject: \(subject)",
            "Date: \(dateFormatter.string(from: date))",
            "Message-ID: \(messageID)",
            "MIME-Version: 1.0",
            "Content-Type: text/plain; charset=\"utf-8\"",
            "Content-Transfer-Encoding: base64",
        ]
        return headers.joined(separator: "\r\n") + "\r\n\r\n" + wrappedBody
    }

    private static func encodeHeader(_ value: String) -> String {
        if value.utf8.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) {
            return value
        }
        return "=?UTF-8?B?\(Data(value.utf8).base64EncodedString())?="
    }
}

/// Line-oriented SMTP dialogue over an NIOAsyncChannel.
private struct SMTPConnection {
    let channel: NIOAsyncChannel<ByteBuffer, ByteBuffer>
    private var iterator: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator
    private var pending = Data()

    init(channel: NIOAsyncChannel<ByteBuffer, ByteBuffer>) {
        self.channel = channel
        self.iterator = channel.inbound.makeAsyncIterator()
    }

    mutating func expectGreeting() async throws {
        let (code, _) = try await readReply()
        guard code == 220 else { throw SMTPError(message: "Unexpected SMTP greeting: \(code)") }
    }

    mutating func command(_ line: String, expect expected: Int) async throws {
        try await sendRaw(line)
        try await expectReply(expected)
    }

    mutating func expectReply(_ expected: Int) async throws {
        let (code, lines) = try await readReply()
        guard code == expected else {
            throw SMTPError(message: "SMTP command failed: expected \(expected), got \(code) (\(lines.last ?? ""))")
        }
    }

    func sendRaw(_ text: String) async throws {
        var buffer = ByteBufferAllocator().buffer(capacity: text.utf8.count + 2)
        buffer.writeString(text + "\r\n")
        try await channel.outbound.write(buffer)
    }

    /// Reads one (possibly multiline) reply. A reply ends at a line whose
    /// fourth character is a space (or which is just the 3-digit code).
    mutating func readReply() async throws -> (code: Int, lines: [String]) {
        var lines: [String] = []
        while true {
            let line = try await readLine()
            lines.append(line)
            guard line.count >= 3, let code = Int(line.prefix(3)) else {
                throw SMTPError(message: "Malformed SMTP reply: \(line)")
            }
            if line.count == 3 || line[line.index(line.startIndex, offsetBy: 3)] == " " {
                return (code, lines)
            }
        }
    }

    private mutating func readLine() async throws -> String {
        while true {
            if let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
                let lineData = pending[pending.startIndex..<newline]
                pending = pending[pending.index(after: newline)...]
                var line = String(decoding: lineData, as: UTF8.self)
                if line.hasSuffix("\r") { line.removeLast() }
                return line
            }
            guard let chunk = try await iterator.next() else {
                throw SMTPError(message: "SMTP connection closed by the server")
            }
            pending.append(Data(chunk.readableBytesView))
        }
    }
}
