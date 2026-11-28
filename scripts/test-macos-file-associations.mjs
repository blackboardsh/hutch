#!/usr/bin/env node
import { spawnSync } from "node:child_process";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

if (process.platform !== "darwin") {
  console.log("Skipping macOS file-association registration on this platform");
  process.exit(0);
}
const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const zig = process.env.ZIG_BINARY || join(root, "vendors", "zig", "zig");
const result = spawnSync(zig, ["test", "src/electrobun.zig", "-lc", "--test-filter", "Electrobun issue 551"], {
  cwd: root, stdio: "inherit", timeout: 120_000,
});
if (result.error) throw result.error;
process.exit(result.status ?? 1);
