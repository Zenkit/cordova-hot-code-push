// Tests for the end-to-end tools: release generator and fake update server.
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';

import { listFiles, makeRelease, md5 } from '../fixtures/make-release.js';
import { createServer } from '../server/server.js';

async function bundle(root) {
	await fs.mkdir(path.join(root, 'assets'), { recursive: true });
	await fs.writeFile(path.join(root, 'index.html'), '<html><body>app</body></html>');
	await fs.writeFile(path.join(root, 'assets', 'app.js'), 'app');
	await fs.writeFile(path.join(root, 'cordova.js'), 'not in the manifest');
	const manifest = [];
	for (const file of ['assets/app.js', 'index.html']) {
		manifest.push({ file, hash: await md5(path.join(root, file)) });
	}
	await fs.writeFile(path.join(root, 'chcp.manifest'), JSON.stringify(manifest));
	await fs.writeFile(path.join(root, 'chcp.json'), JSON.stringify({ content_url: 'x', release: 'A' }));
}

test('make-release marks the release and writes a valid manifest', async () => {
	const tmp = await fs.mkdtemp(path.join(os.tmpdir(), 'hcp-fixtures-'));
	await bundle(path.join(tmp, 'A'));
	await makeRelease({ from: path.join(tmp, 'A'), out: path.join(tmp, 'B'), release: 'B', contentUrl: 'http://x/B' });
	await makeRelease({ from: path.join(tmp, 'B'), out: path.join(tmp, 'C'), release: 'C', contentUrl: 'http://x/C' });

	const files = await listFiles(path.join(tmp, 'C'));
	assert.ok(files.includes('hcp-test/C.txt'));
	assert.ok(!files.includes('hcp-test/B.txt'), 'the previous marker file is removed');
	assert.ok(!files.includes('cordova.js'), 'only manifest files are copied');

	const index = await fs.readFile(path.join(tmp, 'C', 'index.html'), 'utf8');
	assert.equal(index.match(/__hcpTestRelease =/g).length, 1, 'one marker, the old one is replaced');
	assert.match(index, /__hcpTestRelease = "C"/);

	const manifest = JSON.parse(await fs.readFile(path.join(tmp, 'C', 'chcp.manifest'), 'utf8'));
	for (const { file, hash } of manifest) {
		assert.equal(hash, await md5(path.join(tmp, 'C', file)), file);
	}
	assert.deepEqual(JSON.parse(await fs.readFile(path.join(tmp, 'C', 'chcp.json'), 'utf8')), {
		content_url: 'http://x/C',
		release: 'C',
	});
	await fs.rm(tmp, { recursive: true });
});

test('the fake server serves releases and can corrupt or fail files', async () => {
	const tmp = await fs.mkdtemp(path.join(os.tmpdir(), 'hcp-server-'));
	await bundle(path.join(tmp, 'A'));
	const { server, settings } = createServer({ root: tmp });
	await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
	const base = `http://127.0.0.1:${server.address().port}`;
	try {
		assert.equal((await fetch(`${base}/chcp.json`)).status, 404);
		await fetch(`${base}/control?release=A`, { method: 'POST' });
		assert.equal(settings.release, 'A');
		assert.equal(JSON.parse(await (await fetch(`${base}/chcp.json`)).text()).release, 'A');
		assert.equal(await (await fetch(`${base}/releases/A/assets/app.js`)).text(), 'app');

		await fetch(`${base}/control?corrupt=assets/app.js`, { method: 'POST' });
		assert.equal(await (await fetch(`${base}/releases/A/assets/app.js`)).text(), 'appcorrupt');
		await fetch(`${base}/control?corrupt=&fail=assets/app.js`, { method: 'POST' });
		assert.equal((await fetch(`${base}/releases/A/assets/app.js`)).status, 500);
		assert.equal((await fetch(`${base}/releases/../../etc/passwd`)).status, 404);
	} finally {
		server.close();
		await fs.rm(tmp, { recursive: true });
	}
});
