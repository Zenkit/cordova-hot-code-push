// Hot code push 2.0: `window.chcp`. Same callback API as 1.x for the methods that remain.

declare const require: (name: string) => any;

const exec: (
	success: (result: any) => void,
	failure: (error: any) => void,
	service: string,
	action: string,
	args?: unknown[],
) => void = require('cordova/exec');
const channel: { onCordovaReady: { subscribe(fn: () => void): void } } = require('cordova/channel');

const PLUGIN = 'HotCodePush';

export interface ChcpError {
	code: number;
	description: string;
}

export type ChcpCallback<T = unknown> = (error: ChcpError | null, data?: T) => void;

export interface UpdateConfig {
	config: { release: string; content_url: string };
}

export interface UpdateAvailability {
	readyToInstallVersion: string;
	currentVersion: string;
}

export interface VersionInfo {
	currentWebVersion: string;
	readyToInstallWebVersion: string;
	previousWebVersion: string;
	appVersion: string;
	buildVersion: string;
}

/** Error codes, the same numbers as in 1.x. */
export const error = {
	NOTHING_TO_INSTALL: 1,
	NOTHING_TO_UPDATE: 2,
	FAILED_TO_DOWNLOAD_APPLICATION_CONFIG: -1,
	FAILED_TO_DOWNLOAD_CONTENT_MANIFEST: -3,
	FAILED_TO_DOWNLOAD_UPDATE_FILES: -4,
	UPDATE_IS_INVALID: -6,
	FAILED_TO_COPY_NEW_CONTENT_FILES: -8,
	CANT_INSTALL_WHILE_DOWNLOAD_IN_PROGRESS: -14,
	DOWNLOAD_ALREADY_IN_PROGRESS: -17,
	NEW_APPLICATION_CONFIG_IS_INVALID: -19,
} as const;

/** Document events, dispatched with `detail.error` on failures. */
export const event = {
	UPDATE_IS_READY_TO_INSTALL: 'chcp_updateIsReadyToInstall',
	UPDATE_LOAD_FAILED: 'chcp_updateLoadFailed',
	UPDATE_INSTALL_FAILED: 'chcp_updateInstallFailed',
} as const;

function toError(value: unknown): ChcpError {
	if (value && typeof value === 'object' && 'code' in value) {
		return value as ChcpError;
	}
	return { code: error.FAILED_TO_DOWNLOAD_UPDATE_FILES, description: String(value) };
}

function call<T>(action: string, callback?: ChcpCallback<T>, args: unknown[] = []): void {
	exec(
		(data: T) => callback?.(null, data ?? undefined),
		(failure: unknown) => callback?.(toError(failure)),
		PLUGIN,
		action,
		args,
	);
}

function onNativeEvent(message: { event?: string; error?: ChcpError } | undefined): void {
	if (!message?.event) {
		return;
	}
	const detail = message.error ? { error: message.error } : {};
	document.dispatchEvent(new CustomEvent(message.event, { detail }));
}

channel.onCordovaReady.subscribe(() => {
	exec(onNativeEvent, () => {}, PLUGIN, 'jsInit', []);
});

/** Downloads the newest release from the server (doesn't install it). */
export function fetchUpdate(callback?: ChcpCallback<UpdateConfig>, _options?: unknown): void {
	call('jsFetchUpdate', callback);
}

/** Installs a downloaded release and reloads the page. */
export function installUpdate(callback?: ChcpCallback): void {
	call('jsInstallUpdate', callback);
}

/** Succeeds when a downloaded release is waiting for `installUpdate`. */
export function isUpdateAvailableForInstallation(callback: ChcpCallback<UpdateAvailability>): void {
	call('jsIsUpdateAvailableForInstallation', callback);
}

export function getVersionInfo(callback: ChcpCallback<VersionInfo>): void {
	call('jsGetVersionInfo', callback);
}
