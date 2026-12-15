{
  lib,
  stdenvNoCC,
  fetchNpmDeps,
  buildPackages,
  nodejs,
  nodejs-slim,
  esbuild,
  writeText,
  runCommand,
}:

let
  packageJson = lib.importJSON ./package.json;
  packageLock = lib.importJSON ./package-lock.json;

  # Only keep the devDependencies that esbuild bundles into dist/.
  # All other devDependencies (vitest, eslint, typescript, prettier, npm's
  # cross-platform @esbuild/* and @rollup/* binaries, etc.) are stripped so
  # Nix does not fetch ~325 unused packages on every build.
  bundledDevDeps = [
    "@modelcontextprotocol/sdk"
    "@modelcontextprotocol/ext-apps"
    "camunda-bpmn-moddle"
  ];

  lockPackages = packageLock.packages;
  rootEntry = lockPackages."";

  seedNames = lib.attrNames (rootEntry.dependencies or { }) ++ bundledDevDeps;

  resolveDep =
    fromKey: dep:
    let
      parts = lib.splitString "/node_modules/" fromKey;
      prefixes = lib.genList (
        i:
        lib.concatStringsSep "/node_modules/" (lib.take (lib.length parts - i) parts)
        + "/node_modules/${dep}"
      ) (lib.length parts);
      candidates = prefixes ++ [ "node_modules/${dep}" ];
    in
    lib.findFirst (p: lockPackages ? ${p}) null candidates;

  reachableKeys = map (x: x.key) (
    lib.genericClosure {
      startSet = map (name: { key = "node_modules/${name}"; }) (
        lib.filter (name: lockPackages ? "node_modules/${name}") seedNames
      );
      operator =
        { key }:
        let
          entry = lockPackages.${key} or { };
          depNames = lib.attrNames (
            (entry.dependencies or { })
            // (entry.optionalDependencies or { })
            // (entry.peerDependencies or { })
          );
        in
        map (k: { key = k; }) (lib.filter (k: k != null) (map (resolveDep key) depNames));
    }
  );

  keepDevDeps = lib.filterAttrs (name: _: lib.elem name bundledDevDeps);

  prunedPackageJson = writeText "package.json" (
    builtins.toJSON (
      packageJson
      // {
        devDependencies = keepDevDeps (packageJson.devDependencies or { });
      }
    )
  );

  prunedPackageLock = writeText "package-lock.json" (
    builtins.toJSON (
      packageLock
      // {
        packages = {
          "" = rootEntry // {
            devDependencies = keepDevDeps (rootEntry.devDependencies or { });
          };
        }
        // lib.genAttrs reachableKeys (k: lockPackages.${k});
      }
    )
  );

  prunedLockSrc = runCommand "bpmn-js-mcp-lock-src" { } ''
    mkdir -p $out
    cp ${prunedPackageJson} $out/package.json
    cp ${prunedPackageLock} $out/package-lock.json
  '';

  npmHooks = buildPackages.npmHooks.override { inherit nodejs; };
in
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "bpmn-js-mcp";
  version = packageJson.version;

  src = lib.cleanSource ./.;

  postPatch = ''
    cp ${prunedPackageJson} package.json
    cp ${prunedPackageLock} package-lock.json
  '';

  npmDeps = fetchNpmDeps {
    src = prunedLockSrc;
    name = "${finalAttrs.pname}-${finalAttrs.version}-npm-deps";
    hash = "sha256-Ij/FJ3T0HpS6KJuk5GuhF8OKFkC9BeEitPKMi5ongfE=";
  };

  makeCacheWritable = true;
  npmRebuildFlags = [ "--ignore-scripts" ];

  nativeBuildInputs = [
    nodejs
    npmHooks.npmConfigHook
    esbuild
  ];

  # Runtime uses nodejs-slim (no npm, corepack, or build tools in closure).
  buildInputs = [ nodejs-slim ];
  strictDeps = true;
  dontStrip = true;

  # Mirror esbuild.config.mjs using nixpkgs's esbuild binary directly so we
  # never download npm's 27 platform-specific @esbuild/* packages.
  buildPhase = ''
    runHook preBuild

    esbuild src/index.ts \
      --bundle \
      --platform=node \
      --target=node18 \
      --format=cjs \
      --outfile=dist/index.js \
      --external:bpmn-js \
      --external:bpmn-auto-layout \
      --external:bpmn-to-image \
      --external:bpmnlint \
      --external:bpmnlint-plugin-camunda-compat \
      --banner:js='#!/usr/bin/env node'

    esbuild src/mcp-apps/viewer-entry.ts \
      --bundle \
      --platform=browser \
      --target=es2022 \
      --format=iife \
      --outfile=dist/mcp-apps-viewer-bundle.js

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    npm prune --omit=dev --no-save --ignore-scripts
    find node_modules -maxdepth 1 -type d -empty -delete

    local pkgOut="$out/lib/node_modules/${finalAttrs.pname}"
    mkdir -p "$pkgOut" "$out/bin"
    cp -r dist node_modules package.json README.md LICENSE "$pkgOut/"
    chmod +x "$pkgOut/dist/index.js"
    patchShebangs --update --host "$pkgOut/node_modules"
    ln -s "$pkgOut/dist/index.js" "$out/bin/bpmn-js-mcp"

    runHook postInstall
  '';

  meta = {
    description = "MCP server for creating and manipulating BPMN diagrams using bpmn-js";
    license = lib.licenses.mit;
    mainProgram = "bpmn-js-mcp";
    platforms = nodejs-slim.meta.platforms;
  };
})
