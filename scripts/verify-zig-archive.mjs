// Pin SHA-256 only after verifying the release's detached minisign signature
// with the Zig project key at https://ziglang.org/download/.
import { createHash } from "node:crypto";
import { createReadStream, readFileSync } from "node:fs";
import { basename } from "node:path";

const pins = JSON.parse(readFileSync(new URL("./zig-archives.json", import.meta.url)));
const archive = process.argv[2];
const name = basename(archive);
if (!Object.hasOwn(pins, name)) throw new Error("No pinned Zig archive for " + name);
const hash = createHash("sha256");
for await (const chunk of createReadStream(archive)) hash.update(chunk);
const actual = hash.digest("hex");
if (actual !== pins[name]) throw new Error("Zig archive digest mismatch for " + name);
console.log("Verified " + name + " SHA256 " + actual);
