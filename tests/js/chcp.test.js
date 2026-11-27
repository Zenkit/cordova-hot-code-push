// Tests for the built www/chcp.js (run `npm run build` first, `npm run test:js` does).
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { test } from 'node:test';
import vm from 'node:vm';

const source = fs.readFileSync(new URL('../../www/chcp.js', import.meta.url), 'utf8');

// Used with `new`: returning an object from a constructor function makes that the instance
function FakeCustomEvent(type, init) {
	return { type, detail: init.detail };
}

/** Loads chcp.js like Cordova does (cordova.define wraps it into a CommonJS module). */
function load(respond) {
	const calls = [];
	const dispatched = [];
	let ready;
	const exec = (success, failure, service, action, args) => {
		calls.push({ service, action, args });
		respond?.({ action, success, failure });
	};
	const module = { exports: {} };
	const context = {
		require: name => {
			if (name === 'cordova/exec') {
				return exec;
			}
			if (name === 'cordova/channel') {
				return { onCordovaReady: { subscribe: fn => (ready = fn) } };
			}
			throw new Error(`unexpected require ${name}`);
		},
		module,
		exports: module.exports,
		document: { dispatchEvent: event => dispatched.push(event) },
		CustomEvent: FakeCustomEvent,
	};
	vm.runInNewContext(source, context);
	return { chcp: module.exports, calls, dispatched, ready: () => ready() };
}

test('methods call the native actions and map the callback', () => {
	const { chcp, calls } = load(({ action, success, failure }) => {
		if (action === 'jsIsUpdateAvailableForInstallation') {
			success({ readyToInstallVersion: 'B', currentVersion: 'A' });
		}
		if (action === 'jsInstallUpdate') {
			failure({ code: 1, description: 'Nothing to install' });
		}
		if (action === 'jsFetchUpdate') {
			failure('broken');
		}
	});

	let available;
	chcp.isUpdateAvailableForInstallation((error, data) => (available = { error, data }));
	assert.deepEqual(available, { error: null, data: { readyToInstallVersion: 'B', currentVersion: 'A' } });

	let installed;
	chcp.installUpdate(error => (installed = error));
	assert.deepEqual(installed, { code: 1, description: 'Nothing to install' });

	let fetched;
	chcp.fetchUpdate(error => (fetched = error));
	assert.equal(fetched.code, chcp.error.FAILED_TO_DOWNLOAD_UPDATE_FILES);

	assert.deepEqual(
		calls.map(call => [call.service, call.action]),
		[
			['HotCodePush', 'jsIsUpdateAvailableForInstallation'],
			['HotCodePush', 'jsInstallUpdate'],
			['HotCodePush', 'jsFetchUpdate'],
		],
	);
});

test('callbacks are optional', () => {
	const { chcp } = load(({ success }) => success());
	assert.doesNotThrow(() => chcp.fetchUpdate());
	assert.doesNotThrow(() => chcp.installUpdate());
});

test('error codes keep the 1.x numbers', () => {
	const { chcp } = load();
	assert.equal(chcp.error.NOTHING_TO_INSTALL, 1);
	assert.equal(chcp.error.NOTHING_TO_UPDATE, 2);
	assert.equal(chcp.error.DOWNLOAD_ALREADY_IN_PROGRESS, -17);
});

test('native events become document events', () => {
	const { calls, dispatched, ready } = load(({ action, success }) => {
		if (action === 'jsInit') {
			success({ event: 'chcp_updateIsReadyToInstall' });
			success({ event: 'chcp_updateLoadFailed', error: { code: -1, description: 'offline' } });
			success(undefined);
		}
	});
	ready();
	assert.equal(calls[0].action, 'jsInit');
	assert.deepEqual(
		// JSON: the objects come from the script's own realm
		JSON.parse(JSON.stringify(dispatched.map(event => [event.type, event.detail]))),
		[
			['chcp_updateIsReadyToInstall', {}],
			['chcp_updateLoadFailed', { error: { code: -1, description: 'offline' } }],
		],
	);
});
