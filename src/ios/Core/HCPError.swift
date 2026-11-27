import Foundation

/// Errors reported to JavaScript. The numeric codes are the ones of 1.x (`chcp.error`), so existing callers keep working.
public enum HCPError: Error, Equatable {
	case nothingToInstall
	case nothingToUpdate
	case failedToDownloadApplicationConfig(String)
	case failedToDownloadContentManifest(String)
	case failedToDownloadUpdateFiles(String)
	case updateIsInvalid(String)
	case failedToCopyNewContentFiles(String)
	case cantInstallWhileDownloadInProgress
	case downloadAlreadyInProgress
	case newApplicationConfigIsInvalid(String)

	public var code: Int {
		switch self {
		case .nothingToInstall: return 1
		case .nothingToUpdate: return 2
		case .failedToDownloadApplicationConfig: return -1
		case .failedToDownloadContentManifest: return -3
		case .failedToDownloadUpdateFiles: return -4
		case .updateIsInvalid: return -6
		case .failedToCopyNewContentFiles: return -8
		case .cantInstallWhileDownloadInProgress: return -14
		case .downloadAlreadyInProgress: return -17
		case .newApplicationConfigIsInvalid: return -19
		}
	}

	public var description: String {
		switch self {
		case .nothingToInstall: return "Nothing to install"
		case .nothingToUpdate: return "Nothing to update"
		case let .failedToDownloadApplicationConfig(detail): return "Failed to download the application config: \(detail)"
		case let .failedToDownloadContentManifest(detail): return "Failed to download the content manifest: \(detail)"
		case let .failedToDownloadUpdateFiles(detail): return "Failed to download the update files: \(detail)"
		case let .updateIsInvalid(detail): return "The update is invalid: \(detail)"
		case let .failedToCopyNewContentFiles(detail): return "Failed to write the update files: \(detail)"
		case .cantInstallWhileDownloadInProgress: return "Can't install while a download is in progress"
		case .downloadAlreadyInProgress: return "A download is already in progress"
		case let .newApplicationConfigIsInvalid(detail): return "The new application config is invalid: \(detail)"
		}
	}
}
