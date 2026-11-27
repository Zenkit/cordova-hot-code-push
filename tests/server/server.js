#!/usr/bin/env node
// Fake update server for end-to-end tests. Serves releases made by tests/fixtures/make-release.js.
//
//   node tests/server/server.js --root <folder with one subfolder per release> --port 8787 [--release B]
//
//   GET  /chcp.json                     chcp.json of the current release (404 while none is selected)
//   GET  /releases/<release>/<file>     release files
//   POST /control?release=<id>          switch the current release ("none" for 404)
//   POST /control?delay=<ms>            delay every file response (to kill the app mid-download)
//   POST /control?corrupt=<file>        serve <file> with wrong content ("" to reset)
//   POST /control?fail=<file>           answer <file> with 500 ("" to reset)
//   GET  /control                       current settings + request log
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { parseArgs } from 'node:util';

export function createServer({ root }) {
	const settings = { release: null, delay: 0, corrupt: '', fail: '' };
	const log = [];

	const server = http.createServer(async (request, response) => {
		const url = new URL(request.url, 'http://localhost');
		log.push(`${request.method} ${url.pathname}`);

		if (url.pathname === '/control') {
			if (request.method === 'POST') {
				for (const key of ['release', 'delay', 'corrupt', 'fail']) {
					if (url.searchParams.has(key)) {
						const value = url.searchParams.get(key);
						settings[key] = key === 'delay' ? Number(value) : value === 'none' ? null : value;
					}
				}
			}
			response.writeHead(200, { 'content-type': 'application/json' });
			response.end(JSON.stringify({ settings, log: log.slice(-200) }, null, 2));
			return;
		}

		let file = null;
		let name = '';
		if (url.pathname === '/chcp.json' && settings.release) {
			file = path.join(root, settings.release, 'chcp.json');
		} else if (url.pathname.startsWith('/releases/')) {
			const relative = decodeURIComponent(url.pathname.slice('/releases/'.length));
			const resolved = path.resolve(root, relative);
			if (resolved.startsWith(path.resolve(root) + path.sep)) {
				file = resolved;
				name = relative.split('/').slice(1).join('/');
			}
		}
		if (!file || !fs.existsSync(file) || fs.statSync(file).isDirectory()) {
			response.writeHead(404).end();
			return;
		}
		if (settings.delay > 0 && name) {
			await new Promise(resolve => setTimeout(resolve, settings.delay));
		}
		if (name && name === settings.fail) {
			response.writeHead(500).end();
			return;
		}
		let body = fs.readFileSync(file);
		if (name && name === settings.corrupt) {
			body = Buffer.concat([body, Buffer.from('corrupt')]);
		}
		response.writeHead(200, { 'content-length': body.length, 'cache-control': 'no-store' });
		response.end(body);
	});
	return { server, settings, log };
}

if (import.meta.url === `file://${process.argv[1]}`) {
	const { values } = parseArgs({
		options: { root: { type: 'string' }, port: { type: 'string', default: '8787' }, release: { type: 'string' } },
	});
	if (!values.root) {
		console.error('usage: server.js --root <dir> [--port 8787] [--release <id>]');
		process.exit(2);
	}
	const { server, settings } = createServer({ root: values.root });
	settings.release = values.release ?? null;
	server.listen(Number(values.port), '0.0.0.0', () => {
		console.log(`fake update server on :${values.port}, root ${values.root}, release ${settings.release ?? 'none'}`);
	});
}
