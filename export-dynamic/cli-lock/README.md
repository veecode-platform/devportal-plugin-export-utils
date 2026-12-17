# Locked CLI toolchains

`export-dynamic.sh` installs `@red-hat-developer-hub/cli` with `npm ci` from the directory named
after the CLI version, when there is one. Any other version still runs through `npx`.

Why: the CLI pins its version but not all its dependencies, so `npx` builds a different toolchain
each day. On 2026-12-15 five `@backstage/cli-module-*` releases moved to `@backstage/cli-node` 0.4.0
and broke the `backstage-cli` that the CLI carries; on 2026-12-16 a package was announced before npm
served its file. Extra `--package` pins do not fix it: `npx` drops from its install every package
that the calling repository already has, so a pin holds in one workspace and not in the next.

To add a version: create `<version>/package.json` like the existing one, run
`npm install --package-lock-only` in it, export a frontend and a backend plugin, and commit both files.
