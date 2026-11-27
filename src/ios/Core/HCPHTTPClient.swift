import Foundation

public protocol HCPHTTPClient: Sendable {
	func data(from url: URL) async throws -> Data
	/// Downloads to `destination` (which must not exist yet).
	func download(from url: URL, to destination: URL) async throws
}

public struct HCPHTTPStatusError: Error, CustomStringConvertible {
	public let url: URL
	public let status: Int
	public var description: String { "HTTP \(status) for \(url.absoluteString)" }
}

/// URLSession without caches: every update check must see the server's current files.
public final class HCPURLSessionClient: HCPHTTPClient, @unchecked Sendable {
	private let session: URLSession

	public init(timeout: TimeInterval = 60) {
		let configuration = URLSessionConfiguration.ephemeral
		configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
		configuration.urlCache = nil
		configuration.timeoutIntervalForRequest = timeout
		session = URLSession(configuration: configuration)
	}

	public func data(from url: URL) async throws -> Data {
		let (data, response) = try await session.data(from: url)
		try check(response, url)
		return data
	}

	public func download(from url: URL, to destination: URL) async throws {
		let (temp, response) = try await session.download(from: url)
		try check(response, url)
		try FileManager.default.moveItem(at: temp, to: destination)
	}

	private func check(_ response: URLResponse, _ url: URL) throws {
		if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
			throw HCPHTTPStatusError(url: url, status: http.statusCode)
		}
	}
}
