#!/usr/bin/env node
// Creates a synthetic release from an existing www folder (usually the app's bundled www) for end-to-end tests.
//
//   node tests/fixtures/make-release.js --from <www or release folder> --out <folder> --release <id> --content-url <url>
//     [--add <source file>:<path in the release>]... [--manifest-extra <path>]...
//
// --add copies extra files into the release (e.g. a PDF or video to check content types).
// --manifest-extra lists a path in the manifest that the server must not be allowed to deliver (e.g. cordova.js),
// --drop removes a file from the release and its manifest (e.g. index.html), both to test that the app rejects the release.
//
// The release gets a visible marker (fixed banner "hot code push test release <id>" + window.__hcpTestRelease),
// adds `hcp-test/<id>.txt` and drops other `hcp-test/*` files, so every release changes, adds and removes a file.
// chcp.json and chcp.manifest (MD5) are written like the real release pipeline does.
import { createHash } from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import { parseArgs } from 'node:util';

export const MARKER_START = '<!-- hcp-test-marker -->';
export const MARKER_END = '<!-- /hcp-test-marker -->';

export async function listFiles(root, dir = root) {
	const entries = await fs.readdir(dir, { withFileTypes: true });
	const files = await Promise.all(
		entries.map(async entry => {
			const full = path.join(dir, entry.name);
			if (entry.isDirectory()) {
				return listFiles(root, full);
			}
			return [path.relative(root, full).split(path.sep).join('/')];
		}),
	);
	return files.flat();
}

export async function md5(file) {
	return createHash('md5')
		.update(await fs.readFile(file))
		.digest('hex');
}

function markIndex(html, release) {
	const withoutOld = html.replace(new RegExp(`${MARKER_START}[\\s\\S]*?${MARKER_END}\\n?`), '');
	const marker = `${MARKER_START}<script>window.__hcpTestRelease = ${JSON.stringify(release)};</script><div id="hcp-test-release" style="position:fixed;left:8px;bottom:8px;z-index:2147483647;padding:2px 6px;border-radius:4px;background:#d00;color:#fff;font:12px sans-serif;pointer-events:none">hot code push test release ${release}</div>${MARKER_END}\n`;
	return withoutOld.replace('</body>', `${marker}</body>`);
}

export async function makeRelease({ from, out, release, contentUrl, add = [], manifestExtra = [], drop = [] }) {
	const source = JSON.parse(await fs.readFile(path.join(from, 'chcp.manifest'), 'utf8'));
	await fs.rm(out, { recursive: true, force: true });
	await fs.mkdir(out, { recursive: true });

	const files = source.map(entry => entry.file).filter(file => !file.startsWith('hcp-test/'));
	for (const file of files) {
		await fs.mkdir(path.dirname(path.join(out, file)), { recursive: true });
		await fs.copyFile(path.join(from, file), path.join(out, file));
	}
	const index = path.join(out, 'index.html');
	await fs.writeFile(index, markIndex(await fs.readFile(index, 'utf8'), release));
	await fs.mkdir(path.join(out, 'hcp-test'), { recursive: true });
	await fs.writeFile(path.join(out, 'hcp-test', `${release}.txt`), `release ${release}\n`);
	for (const spec of add) {
		const [sourceFile, target] = spec.split(':');
		await fs.mkdir(path.dirname(path.join(out, target)), { recursive: true });
		await fs.copyFile(sourceFile, path.join(out, target));
	}
	for (const file of manifestExtra) {
		await fs.mkdir(path.dirname(path.join(out, file)), { recursive: true });
		await fs.writeFile(path.join(out, file), 'must not be served from a release');
	}
	for (const file of drop) {
		await fs.rm(path.join(out, file), { force: true });
	}

	const manifest = [];
	for (const file of (await listFiles(out)).toSorted()) {
		manifest.push({ file, hash: await md5(path.join(out, file)) });
	}
	await fs.writeFile(path.join(out, 'chcp.manifest'), JSON.stringify(manifest, null, 2));
	await fs.writeFile(path.join(out, 'chcp.json'), JSON.stringify({ content_url: contentUrl, release }, null, 2));
	return { files: manifest.length };
}

if (import.meta.url === `file://${process.argv[1]}`) {
	const { values } = parseArgs({
		options: {
			'from': { type: 'string' },
			'out': { type: 'string' },
			'release': { type: 'string' },
			'content-url': { type: 'string' },
			'add': { type: 'string', multiple: true },
			'manifest-extra': { type: 'string', multiple: true },
			'drop': { type: 'string', multiple: true },
		},
	});
	if (!values.from || !values.out || !values.release || !values['content-url']) {
		console.error('usage: make-release.js --from <dir> --out <dir> --release <id> --content-url <url>');
		process.exit(2);
	}
	const result = await makeRelease({
		from: values.from,
		out: values.out,
		release: values.release,
		contentUrl: values['content-url'],
		add: values.add,
		manifestExtra: values['manifest-extra'],
		drop: values.drop,
	});
	console.log(`release ${values.release}: ${result.files} files in ${values.out}`);
}
