import { defineConfig } from 'oxfmt';

// Indentation, line width and line endings come from .editorconfig.
export default defineConfig({
	singleQuote: true,
	quoteProps: 'consistent',
	arrowParens: 'avoid',
	sortPackageJson: { sortScripts: true },
	sortImports: {
		groups: [
			'type-import',
			['type-parent', 'type-sibling', 'type-index', 'type-internal'],
			'value-builtin',
			'value-external',
			'value-internal',
			['value-parent', 'value-sibling', 'value-index'],
			'unknown',
		],
	},
});
