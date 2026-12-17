import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import {
  constants,
  copyFileSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";

const { values: options } = parseArgs({
  options: {
    archive: { type: "string" },
    output: { type: "string" },
    "app-root": { type: "string" },
    "signing-helper": { type: "string" },
  },
});
if (process.platform !== "darwin") {
  throw new Error("Nano macOS runtime packaging must run on macOS.");
}

const dependsRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const appRoot = resolve(options["app-root"] ?? join(dependsRoot, "..", "..", "app"));
const signingHelper = resolve(options["signing-helper"] ?? join(appRoot, "scripts", "macos-sign-runtime.sh"));
const outputRoot = resolve(options.output ?? join(dependsRoot, "release", "local-ai-runtime", "macos-aarch64"));
const version = "0.6.0";
const source = {
  package: "zoneclip-cohere-nano-metal",
  version,
  url: "https://media.zoneclip.ai/local-ai-runtime/macos-aarch64/asr-macos-aarch64-cohere-nano-0.6.0-6c40d3397bfc.zip",
  sizeBytes: 3060440,
  sha256: "6c40d3397bfc1340032c0484752e90bae15040743572547af87ad3355e435108",
};
const libraries = [
  "libggml-base.dylib",
  "libggml-cpu.dylib",
  "libggml-metal.dylib",
  "libggml.dylib",
  "libtranscribe.dylib",
];

if (!statSync(signingHelper).isFile()) throw new Error(`Signing helper is missing: ${signingHelper}`);
mkdirSync(outputRoot, { recursive: true });
const scratch = mkdtempSync(join(outputRoot, ".staging-"));
const stage = join(scratch, "runtime");

try {
  const sourceArchive = options.archive ? resolve(options.archive) : join(scratch, "source.zip");
  if (!options.archive) {
    execFileSync("/usr/bin/curl", ["--fail", "--location", "--retry", "3", "--output", sourceArchive, source.url], {
      stdio: "inherit",
    });
  }
  if (statSync(sourceArchive).size !== source.sizeBytes || sha256(sourceArchive) !== source.sha256) {
    throw new Error("The Nano macOS archive does not match the pinned source size and SHA-256.");
  }

  const entries = execFileSync("/usr/bin/unzip", ["-Z", "-1", sourceArchive], { encoding: "utf8" })
    .split("\n")
    .filter((entry) => entry && !entry.endsWith("/"))
    .map((entry) => ({ entry, path: entry.replace(/^(\.\/)+/, "") }));
  const paths = entries.map(({ path }) => path);
  if (new Set(paths).size !== paths.length) throw new Error("The Nano archive contains duplicate file paths.");
  const actualLibraries = paths.filter((path) => path.endsWith(".dylib")).sort();
  if (JSON.stringify(actualLibraries) !== JSON.stringify(libraries)) {
    throw new Error("The Nano macOS archive library inventory does not match the pinned package.");
  }
  if (!paths.some((path) => path.startsWith("licenses/"))) {
    throw new Error("The Nano macOS archive is missing its licenses.");
  }
  for (const { entry, path } of entries) {
    if ((!libraries.includes(path) && !path.startsWith("licenses/")) ||
        path.split("/").some((part) => !part || part === "." || part === "..") ||
        /[\\:*?\[\]\r\n]/.test(path)) {
      throw new Error(`Unexpected or unsafe Nano archive entry: ${entry}`);
    }
    // Read each allowed entry into a new regular file, never creating archive symlinks.
    const destination = join(stage, path);
    mkdirSync(dirname(destination), { recursive: true });
    const contents = execFileSync("/usr/bin/unzip", ["-p", sourceArchive, entry], { maxBuffer: 64 * 1024 * 1024 });
    writeFileSync(destination, contents, { flag: "wx" });
  }
  for (const library of libraries) {
    execFileSync("/usr/bin/lipo", ["-verify_arch", "arm64", join(stage, library)], { stdio: "inherit" });
  }
  execFileSync("/bin/bash", [signingHelper, stage, "com.zoneclip.nano"], {
    stdio: "inherit",
    env: { ...process.env, ZONECLIP_RELEASE: "1" },
  });

  paths.sort();
  const sourceManifest = {
    schemaVersion: 1,
    component: "cohere-nano",
    version,
    platform: "macos-aarch64",
    backend: "metal",
    fallbackBackend: "cpu",
    source,
    files: paths.map((path) => fileRecord(stage, path)),
  };
  writeJson(join(stage, "source-manifest.json"), sourceManifest);
  paths.push("source-manifest.json");
  paths.sort();
  const archivePath = join(scratch, "runtime.zip");
  execFileSync("/usr/bin/ditto", ["-c", "-k", "--norsrc", stage, archivePath], { stdio: "inherit" });
  const archiveSha256 = sha256(archivePath);
  const archiveName = `asr-macos-aarch64-cohere-nano-${version}-${archiveSha256.slice(0, 12)}.zip`;
  const manifestName = archiveName.replace(/\.zip$/, ".json");
  const manifest = {
    schemaVersion: 1,
    component: "asr",
    model: "cohere-transcribe-2-nano",
    version,
    platform: "macos-aarch64",
    backend: "metal",
    archive: archiveName,
    objectKey: `macos-aarch64/${archiveName}`,
    sizeBytes: statSync(archivePath).size,
    sha256: archiveSha256,
    source,
    files: paths.map((path) => fileRecord(stage, path)),
  };
  const manifestPath = join(scratch, manifestName);
  writeJson(manifestPath, manifest);
  publishLocalFile(archivePath, join(outputRoot, archiveName));
  publishLocalFile(manifestPath, join(outputRoot, manifestName));
  console.log(`Prepared immutable signed Nano Metal runtime: ${join(outputRoot, archiveName)}`);
  console.log(`Manifest: ${join(outputRoot, manifestName)}`);
  console.log(`SHA-256: ${archiveSha256}; bytes: ${manifest.sizeBytes}`);
} finally {
  if (dirname(scratch) !== outputRoot) throw new Error("Refusing to clean staging outside the output directory.");
  rmSync(scratch, { recursive: true, force: true });
}

function sha256(path) {
  return createHash("sha256").update(readFileSync(path)).digest("hex");
}

function fileRecord(root, path) {
  const absolutePath = join(root, path);
  return { path, sizeBytes: statSync(absolutePath).size, sha256: sha256(absolutePath) };
}

function writeJson(path, value) {
  writeFileSync(path, `${JSON.stringify(value, null, 2)}\n`);
}

function publishLocalFile(sourcePath, destination) {
  try {
    copyFileSync(sourcePath, destination, constants.COPYFILE_EXCL);
  } catch (error) {
    if (error.code !== "EEXIST") throw error;
    if (sha256(sourcePath) !== sha256(destination)) {
      throw new Error(`Refusing to overwrite an existing immutable artifact: ${destination}`);
    }
  }
}
