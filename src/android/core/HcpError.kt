package com.zenkit.hotcodepush.core

/** Errors reported to JavaScript. The numeric codes are the ones of 1.x (`chcp.error`). */
sealed class HcpError(val code: Int, message: String) : Exception(message) {
	object NothingToInstall : HcpError(1, "Nothing to install")

	object NothingToUpdate : HcpError(2, "Nothing to update")

	class FailedToDownloadApplicationConfig(detail: String) : HcpError(-1, "Failed to download the application config: $detail")

	class FailedToDownloadContentManifest(detail: String) : HcpError(-3, "Failed to download the content manifest: $detail")

	class FailedToDownloadUpdateFiles(detail: String) : HcpError(-4, "Failed to download the update files: $detail")

	class UpdateIsInvalid(detail: String) : HcpError(-6, "The update is invalid: $detail")

	class FailedToCopyNewContentFiles(detail: String) : HcpError(-8, "Failed to write the update files: $detail")

	object CantInstallWhileDownloadInProgress : HcpError(-14, "Can't install while a download is in progress")

	object DownloadAlreadyInProgress : HcpError(-17, "A download is already in progress")

	class NewApplicationConfigIsInvalid(detail: String) : HcpError(-19, "The new application config is invalid: $detail")
}
