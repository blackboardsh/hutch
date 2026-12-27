import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  realpathSync,
  rmSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join, resolve } from "node:path";
import test from "node:test";
import { createCoreFixture, hostContract, writeFixtureFile } from "./v2-devkit-fixture.js";

// The fake toolchain uses POSIX scripts. This exercises real Hutch packaging,
// app sealing and the helper's argument contract without downloading WABT.
test(
  "Spark releaseFast replaces the guest and the runner as one unit",
  { skip: process.platform === "win32", timeout: 120000 },
  () => {
    const root = resolve(import.meta.dirname, "../..");
    const hutch = join(root, "zig-out/bin/hutch");
    const scratch = realpathSync(mkdtempSync(join(tmpdir(), "spark build ")));
    const core = join(scratch, "core");
    const project = join(scratch, "project");
    const host = hostContract();
    const mac = host.os === "macos";
    const build = join(project, "build", "dev-" + host.key);
    const dir = join(build, mac ? "Spark-dev.app/Contents" : "Spark-dev");
    const bin = join(dir, mac ? "MacOS" : "bin");
    const guest = join(bin, mac ? "spark-guest.dylib" : "spark-guest.so");
    const version = "2.0.0-test.spark";
    const wasm = Buffer.from("0061736d01000000", "hex");
    const env = {
      ...process.env,
      HUTCH_ENGINE_BINARY: join(root, "zig-out/bin/hutch-engine"),
      HUTCH_NO_UPDATE_CHECK: "1",
    };
    try {
      const selected =
        process.env.COTTONTAIL_BINARY ||
        process.env.DASH_COTTONTAIL ||
        spawnSync(hutch, ["cottontail", "path"], { cwd: root, env, encoding: "utf8" }).stdout.trim();
      assert.ok(existsSync(selected), "Run Hutch setup or set COTTONTAIL_BINARY");
      Object.assign(env, {
        COTTONTAIL_BINARY: selected,
        DASH_COTTONTAIL: selected,
        HUTCH_ELECTROBUN_DEVKIT_ROOT: core,
        HUTCH_HOME: join(scratch, "hutch"),
        DASH_HOME: join(scratch, "dash"),
        DASH_RELEASE_OFFLINE: "1",
        PATH: scratch + delimiter + env.PATH,
        SPARK_TEST_TARGET: host.key,
        SPARK_TEST_OUTPUT: guest,
      });
      delete env.HUTCH_ELECTROBUN_BUILD_LOCK;
      delete env.COTTONTAIL_ELECTROBUN_PACKAGE;
      createCoreFixture(core, version, host);
      writeFixtureFile(
        join(project, "hutch.config.ts"),
        `export default { electrobun: { version: "${version}" } }`,
      );
      writeFixtureFile(join(project, "app.wasm"), wasm);
      writeFixtureFile(join(project, "view.html"), "<main/>");
      const run = (cmd, args) => spawnSync(cmd, args, { cwd: project, env, encoding: "utf8", timeout: 30000 });
      const success = (result) =>
        assert.equal(result.status, 0, result.stderr || result.stdout || String(result.error));
      function buildApp(optimize, thunder = true) {
        writeFixtureFile(
          join(project, "electrobun.config.ts"),
          `export default {
        app: { name: "Spark", identifier: "dev.electrobun.test.spark", version:"1.0.0" },
        build: {
          spark: ${JSON.stringify({ entrypoint: "app.wasm", optimize })},
          mac: { bundleThunder: ${thunder} },
          linux: { bundleThunder: ${thunder} },
        }
      }`,
        );
        return run(hutch, ["electrobun", "build", "--env=dev"]);
      }
      if (mac) {
        // The dev bundle must contain real signed code. A tiny Mach-O suffices.
        writeFixtureFile(join(scratch, "main.c"), "int main(void) { return 0; }\n");
        success(run("/usr/bin/clang", [join(scratch, "main.c"), "-o", join(core, "launcher")]));
        success(run("/usr/bin/clang", ["-dynamiclib", join(scratch, "main.c"), "-o", join(core, "stub.dylib")]));
        success(run("/usr/bin/codesign", ["--force", "--sign", "-", join(core, "stub.dylib")]));
        success(run("/usr/bin/codesign", ["--force", "--sign", "-", join(core, "launcher")]));
        for (const file of readdirSync(core)) {
          if (file.endsWith(".dylib") && file !== "stub.dylib")
            copyFileSync(join(core, "stub.dylib"), join(core, file));
          if (["bspatch", "bsdiff", "zig-zstd", "process_helper"].includes(file))
            copyFileSync(join(core, "launcher"), join(core, file));
        }
      }
      const stub = (file) => {
        if (mac) {
          copyFileSync(join(core, "launcher"), join(core, file));
          success(run("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", file, join(core, file)]));
          return;
        }
        writeFixtureFile(join(core, file), "#!/bin/sh\n# " + file + "\n");
        chmodSync(join(core, file), 0o755);
      };
      stub("hop");
      assert.match(buildApp("fast").stderr, /build.spark.optimize must be releaseSmall or releaseFast/);
      success(buildApp());
      if (mac) {
        assert.equal(existsSync(join(dir, "Resources/AppIcon.icns")), false);
        assert.doesNotMatch(readFileSync(join(dir, "Info.plist"), "utf8"), /CFBundleIconFile/);
      }
      assert.deepEqual(readFileSync(join(dir, "Resources/main.wasm")), wasm);
      assert.equal(existsSync(guest), false);
      assert.match(buildApp("releaseFast").stderr, /hop-fast/);
      stub("hop-fast");
      stub("hop-ui-fast");
      assert.match(buildApp("releaseFast").stderr, /requires a Spark AOT compiler/);
      writeFixtureFile(join(scratch, "zig"), '#!/bin/sh\n[ "$1" = version ] && echo 0.16.0\n');
      chmodSync(join(scratch, "zig"), 0o755);
      writeFixtureFile(
        join(core, "spark-aot/compile.mjs"),
        `
      import { copyFileSync, writeFileSync } from "node:fs";
      import { join } from "node:path";
      const args = process.argv.slice(2);
      const expected = ["--wasm", join(process.cwd(), "app.wasm"), "--target", process.env.SPARK_TEST_TARGET,
        "--out", process.env.SPARK_TEST_OUTPUT, "--zig", "zig"];
      if (JSON.stringify(args) !== JSON.stringify(expected)) throw Error(JSON.stringify({args, expected}));
      if (process.platform === "darwin") copyFileSync(join(process.env.HUTCH_ELECTROBUN_DEVKIT_ROOT, "stub.dylib"), args[5]);
      else writeFileSync(args[5], "compiled");
    `,
      );
      for (const thunder of [true, false]) {
        success(buildApp("releaseFast", thunder));
        assert.ok(existsSync(guest));
        assert.deepEqual(
          readFileSync(join(bin, "spark")),
          readFileSync(join(core, thunder ? "hop-fast" : "hop-ui-fast")),
        );
        assert.ok(!readdirSync(dir, { recursive: true }).some((path) => path.endsWith(".wasm")));
        assert.equal(readFileSync(join(dir, "Resources/view.html"), "utf8"), "<main/>");
        if (mac)
          success(run("/usr/bin/codesign", ["--verify", "--strict", "--deep", join(build, "Spark-dev.app")]));
      }
      writeFixtureFile(join(core, "spark-aot/compile.mjs"), "throw Error('broken compiler')");
      assert.match(buildApp("releaseFast").stderr, /Spark releaseFast compilation failed/);
      assert.equal(existsSync(join(dir, "Resources/main.wasm")), false);
      success(buildApp("releaseSmall"));
      assert.deepEqual(readFileSync(join(dir, "Resources/main.wasm")), wasm);
      assert.equal(existsSync(guest), false);
    } finally {
      rmSync(scratch, { recursive: true, force: true });
    }
  },
);
