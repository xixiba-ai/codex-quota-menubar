import Foundation
import CryptoKit

/// Public, credential-free GitHub transport. Bytes go directly to a private file.
final class UpdateHTTPClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Failure: Error { case unsafeURL, response, tooLarge, sizeMismatch, checksum, cancelled }
    private var continuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var output: FileHandle?
    private var received: Int64 = 0
    private let limit: Int64
    private let expectedSize: Int64?
    private let metadataOnly: Bool
    private let protocolClasses: [AnyClass]?
    private let progress: @Sendable (Int64) -> Void
    private var response: HTTPURLResponse?
    private var failure: Error?
    private var redirects = 0
    private let lock = NSLock()
    private var cancelled = false

    init(limit: Int64, expectedSize: Int64? = nil, metadataOnly: Bool = false,
         protocolClasses: [AnyClass]? = nil, progress: @escaping @Sendable (Int64) -> Void = { _ in }) {
        self.limit = limit; self.expectedSize = expectedSize
        self.metadataOnly = metadataOnly; self.protocolClasses = protocolClasses; self.progress = progress
    }

    static func allowed(_ url: URL, metadataOnly: Bool = false) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, url.fragment == nil else { return false }
        if metadataOnly {
            return url.host == "api.github.com" && url.path == "/repos/xixiba-ai/codex-quota-menubar/releases"
        }
        if url.host == "github.com" {
            return url.path.hasPrefix("/xixiba-ai/codex-quota-menubar/releases/download/")
        }
        return url.host == "release-assets.githubusercontent.com" || url.host == "objects.githubusercontent.com" || url.host == "github-releases.githubusercontent.com"
    }

    static func metadata(request: URLRequest) async throws -> (Data, URLResponse) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let client = UpdateHTTPClient(limit: 2 * 1024 * 1024, metadataOnly: true)
        let response = try await client.download(request: request, to: file)
        return (try Data(contentsOf: file), response)
    }

    func download(request: URLRequest, to url: URL) async throws -> HTTPURLResponse {
        guard let address = request.url, Self.allowed(address, metadataOnly: metadataOnly),
              request.value(forHTTPHeaderField: "Authorization") == nil else { throw Failure.unsafeURL }
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw Failure.response }
        output = try FileHandle(forWritingTo: url)
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let configuration = URLSessionConfiguration.ephemeral
                if let protocolClasses { configuration.protocolClasses = protocolClasses }
                configuration.httpCookieStorage = nil
                configuration.httpShouldSetCookies = false
                configuration.urlCredentialStorage = nil
                configuration.urlCache = nil
                configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
                configuration.timeoutIntervalForRequest = 30
                configuration.timeoutIntervalForResource = 600
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                self.session = session
                var safe = request
                safe.httpMethod = "GET"
                safe.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                safe.setValue("CodexQuotaMenuBar-Updater", forHTTPHeaderField: "User-Agent")
                lock.lock()
                let task = session.dataTask(with: safe)
                self.task = task
                if cancelled { task.cancel() }
                task.resume()
                lock.unlock()
            }
        }, onCancel: { self.cancel() })
    }

    func cancel() {
        lock.lock(); cancelled = true; task?.cancel(); lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        redirects += 1
        guard redirects <= 5, let url = request.url, Self.allowed(url, metadataOnly: metadataOnly) else {
            failure = Failure.unsafeURL; completionHandler(nil); task.cancel(); return
        }
        var clean = URLRequest(url: url)
        clean.timeoutInterval = 30
        clean.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        clean.setValue("CodexQuotaMenuBar-Updater", forHTTPHeaderField: "User-Agent")
        completionHandler(clean)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let url = http.url, Self.allowed(url, metadataOnly: metadataOnly) else {
            failure = Failure.response; completionHandler(.cancel); return
        }
        guard response.expectedContentLength <= limit else {
            failure = Failure.tooLarge; completionHandler(.cancel); return
        }
        self.response = http; completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        received += Int64(data.count)
        guard received <= limit else { failure = Failure.tooLarge; dataTask.cancel(); return }
        do { try output?.write(contentsOf: data); progress(received) }
        catch { failure = error; dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? output?.close(); output = nil
        let result: Result<HTTPURLResponse, Error>
        if let failure { result = .failure(failure) }
        else if let error { result = .failure(error) }
        else if let expectedSize, received != expectedSize { result = .failure(Failure.sizeMismatch) }
        else if received == 0 { result = .failure(Failure.response) }
        else if let response { result = .success(response) }
        else { result = .failure(Failure.response) }
        continuation?.resume(with: result); continuation = nil
        session.finishTasksAndInvalidate(); self.session = nil
        lock.lock(); self.task = nil; lock.unlock()
    }
}

enum UpdateChecksum {
    static func sha256(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let bytes = try handle.read(upToCount: 1024 * 1024), !bytes.isEmpty { hash.update(data: bytes) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func digest(_ value: String?) throws -> String? {
        guard let value else { return nil }
        guard value.hasPrefix("sha256:"), let hash = validHash(String(value.dropFirst(7))) else { throw UpdateHTTPClient.Failure.checksum }
        return hash
    }

    static func validHash(_ value: String) -> String? {
        guard value.count == 64, value.allSatisfy({ $0.isASCII && ($0.isNumber || ("a"..."f").contains(String($0).lowercased())) }) else { return nil }
        return value.lowercased()
    }

    static func manifestHash(_ data: Data, name: String) throws -> String {
        guard data.count <= 64 * 1024, let text = String(data: data, encoding: .utf8) else { throw UpdateHTTPClient.Failure.checksum }
        var matches: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.count == 2, String(parts[1]).trimmingCharacters(in: CharacterSet(charactersIn: "*")) == name,
               let hash = validHash(String(parts[0])) { matches.append(hash) }
        }
        guard matches.count == 1 else { throw UpdateHTTPClient.Failure.checksum }
        return matches[0]
    }
}
