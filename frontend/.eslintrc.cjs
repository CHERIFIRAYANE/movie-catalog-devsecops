module.exports = {
  root: true, // don't look for other configs in parent folders
  env: { browser: true, es2022: true, node: true }, // known globals: window, document, process...
  parserOptions: {
    ecmaVersion: "latest", // modern JS: import/export, arrow functions...
    sourceType: "module", // files are ES modules
    ecmaFeatures: { jsx: true }, // understand <Component /> syntax
  },
  rules: {
    // ← new
    // React 19 removed propTypes checks; props will be typed with TypeScript later, not PropTypes  // ← new
    "react/prop-types": "off", // ← new
  },
  settings: { react: { version: "detect" } }, // read the React version from package.json
  extends: [
    "eslint:recommended", // ESLint's base rules (unused vars, undefined names...)
    "plugin:react/recommended", // React rules
    "plugin:react/jsx-runtime", // React 17+: no need to import React in every file
    "plugin:react-hooks/recommended", // the hooks rules (the "hook inside if" bug)
  ],
  overrides: [
    {
      files: ["**/*.test.js", "**/*.test.jsx"], // only for test files:
      globals: {
        describe: "readonly",
        it: "readonly",
        test: "readonly",
        expect: "readonly",
        vi: "readonly",
        beforeEach: "readonly",
        afterEach: "readonly",
      },
    },
  ],
};
