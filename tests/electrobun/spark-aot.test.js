import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdtempSync,
  readFileSync,
  readlinkSync,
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
      function buildApp(optimize, thunder = true, treeshake, options = {}) {
        const { managedUpdateControls, copy, release, packageTarget } = options;
        writeFixtureFile(
          join(project, "electrobun.config.ts"),
          `export default {
        app: { name: "Spark", identifier: "dev.electrobun.test.spark", version:"1.0.0" },
        release: ${JSON.stringify(release ?? {})},
        build: {
          spark: ${JSON.stringify({ entrypoint: "app.wasm", optimize, treeshake, managedUpdateControls })},
          copy: ${JSON.stringify(copy ?? {})},
          mac: ${JSON.stringify({ bundleThunder: thunder, packageTarget, createDmg: false })},
          linux: ${JSON.stringify({ bundleThunder: thunder, packageTarget })},
        }
      }`,
        );
        return run(hutch, ["electrobun", "build", packageTarget ? "--env=canary" : "--env=dev"]);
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
      // The portable test executes the launcher to verify the copied mode.
      if (!mac) stub("launcher");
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
      // A devkit controls eligibility. Exercise the exact helper arguments,
      // all three hosts, full fallback on edit and failed analysis.
      assert.match(buildApp(undefined, true, "true").stderr, /build.spark.treeshake must be a boolean/);
      const oldKit = buildApp(undefined, true, true);
      success(oldKit);
      assert.match(oldKit.stderr, /devkit lacks Spark treeshake support/);
      const helper = join(core, "spark-treeshake.mjs");
      writeFixtureFile(
        helper,
        `
          import { readFileSync } from "node:fs";
          import { join } from "node:path";
          const [modulePath, resources] = process.argv.slice(2);
          if (modulePath !== join(process.cwd(), "app.wasm") || readFileSync(modulePath).length !== 8)
            throw Error("missing guest");
          const view = readFileSync(join(resources, "view.html"), "utf8");
          if (view === "<main>UI</main>") process.exit(3);
          if (view !== "<gpuview/>") {
            console.error("requires full UI");
            process.exit(2);
          }
        `,
      );
      const fullFiles = [
        ...[host.core, host.native, host.asar].map((file) => join(bin, file)),
        ...["preload-full.js", "preload-sandboxed.js"].map((file) => join(dir, "Resources", file)),
      ];
      const updater = ["bspatch", "zig-zstd"].map((file) => join(bin, file));
      const manager = join(dir, "Resources/uninstall");
      const checkDevTools = () => {
        for (const file of [...updater, manager]) assert.equal(existsSync(file), false, file);
      };
      checkDevTools(); // An older kit still uses the dev channel.
      for (const updateAuthority of ["none", "external", "direct"]) {
        success(buildApp("releaseSmall", true, false, { release: { updateAuthority } }));
        assert.ok(existsSync(manager));
        for (const file of updater) assert.equal(existsSync(file), updateAuthority === "direct", file);
      }
      writeFixtureFile(join(project, "view.html"), "<main>UI</main>");
      const missingUI = buildApp("releaseSmall", true, true);
      success(missingUI);
      assert.match(missingUI.stderr, /devkit lacks the selected Spark runner/);
      assert.deepEqual(readFileSync(join(bin, "spark")), readFileSync(join(core, "hop")));
      stub("hop-ui");
      // build.copy targets Resources/app. Same-named assets must not change
      // the files in Resources inspected by the selector and read at runtime.
      writeFixtureFile(join(project, "style.css"), "main {}");
      writeFixtureFile(join(project, "override.html"), "<gpuview/>");
      writeFixtureFile(join(project, "override.css"), "view {}");
      const copy = { "override.html": "view.html", "override.css": "style.css" };
      const managed = { managedUpdateControls: true, release: { managed: { appId: "app_test" } } };
      for (const optimize of ["releaseSmall", "releaseFast"]) {
        success(buildApp(optimize, true, true, { ...managed, copy }));
        checkDevTools();
        const fast = optimize === "releaseFast";
        assert.deepEqual(readFileSync(join(bin, "spark")), readFileSync(join(core, fast ? "hop-ui-fast" : "hop-ui")));
        assert.equal(existsSync(guest), fast);
        assert.equal(existsSync(join(dir, "Resources/main.wasm")), !fast);
        for (const file of fullFiles) assert.ok(existsSync(file), file);
        assert.equal(readFileSync(join(dir, "Resources/view.html"), "utf8"), "<main>UI</main>");
        assert.equal(readFileSync(join(dir, "Resources/style.css"), "utf8"), "main {}");
        assert.equal(readFileSync(join(dir, "Resources/app/view.html"), "utf8"), "<gpuview/>");
        assert.equal(readFileSync(join(dir, "Resources/app/style.css"), "utf8"), "view {}");
      }
      // Portable distributions own no update feed, even for projects that
      // publish their regular installed builds through managed hosting.
      success(buildApp("releaseSmall", true, true, { ...managed, packageTarget: "portable" }));
      const artifacts = join(project, "artifacts");
      const outputs = readdirSync(artifacts, { withFileTypes: true });
      assert.equal(outputs.length, 1, "portable should not produce installer, patch, or update artifacts");
      assert.ok(outputs[0].isDirectory());
      assert.match(outputs[0].name, mac ? /-portable\.app$/ : /-portable$/);
      const portable = join(artifacts, outputs[0].name, mac ? "Contents" : "");
      const executables = join(portable, mac ? "MacOS" : "bin");
      const resources = join(portable, "Resources");
      success(run(join(executables, "launcher"), []));
      if (mac) {
        success(run("/usr/bin/codesign", ["--verify", "--deep", "--strict", join(artifacts, outputs[0].name)]));
      } else {
        assert.ok(!readdirSync(portable).some(name => name.endsWith(".desktop")));
        assert.equal(readlinkSync(join(portable, "AppRun")), "bin/launcher");
        success(run(join(portable, "AppRun"), []));
      }
      assert.deepEqual(readFileSync(join(executables, "spark")), readFileSync(join(core, "hop-ui")));
      assert.deepEqual(readFileSync(join(resources, "main.wasm")), wasm);
      for (const file of ["bspatch", "zig-zstd", "extractor"]) {
        assert.equal(existsSync(join(executables, file)), false, file);
      }
      assert.equal(existsSync(join(resources, "uninstall")), false);
      for (const file of ["build.json", "version.json"]) {
        const metadata = JSON.parse(readFileSync(join(resources, file), "utf8"));
        assert.equal(metadata.packageTarget, "portable", file);
        assert.equal(metadata.updateAuthority, "none", file);
        assert.ok(!("managedUpdateControls" in metadata), file);
        assert.ok(!("managed" in metadata), file);
        if (file === "version.json") assert.equal(metadata.baseUrl, "");
      }
      stub("spark-compact");
      stub("spark-compact-fast");
      writeFixtureFile(join(project, "view.html"), "<gpuview/>");
      // The same source has a configured update feed. Only the installed
      // distribution needs the full host's managed update services.
      success(buildApp("releaseSmall", true, true, { ...managed, packageTarget: "portable" }));
      assert.deepEqual(readFileSync(join(executables, "spark")), readFileSync(join(core, "spark-compact")));
      for (const file of [host.core, host.native, host.asar, "bspatch", "zig-zstd"])
        assert.equal(existsSync(join(executables, file)), false, file);
      for (const file of ["uninstall", "preload-full.js", "preload-sandboxed.js"])
        assert.equal(existsSync(join(resources, file)), false, file);
      assert.equal(JSON.parse(readFileSync(join(resources, "version.json"), "utf8")).updateAuthority, "none");
      const managedScene = buildApp("releaseSmall", true, true, managed);
      success(managedScene);
      assert.match(managedScene.stderr, /managed release updates/);
      assert.deepEqual(readFileSync(join(bin, "spark")), readFileSync(join(core, "hop")));
      for (const file of fullFiles) assert.ok(existsSync(file), file);
      for (const optimize of ["releaseSmall", "releaseFast"]) {
        writeFixtureFile(join(project, "view.html"), "<gpuview/>");
        success(buildApp(optimize, true, true, { managedUpdateControls: true }));
        checkDevTools();
        const fast = optimize === "releaseFast";
        assert.deepEqual(readFileSync(join(bin, "spark")), readFileSync(join(core, fast ? "spark-compact-fast" : "spark-compact")));
        assert.ok(existsSync(join(bin, "launcher")));
        assert.equal(existsSync(guest), fast);
        assert.equal(existsSync(join(dir, "Resources/main.wasm")), !fast);
        for (const file of fullFiles) assert.ok(!existsSync(file), file);
        writeFixtureFile(join(project, "view.html"), "<main/>");
        const fallback = buildApp(optimize, true, true);
        success(fallback);
        checkDevTools();
        assert.match(fallback.stderr, /requires full UI/);
        assert.deepEqual(readFileSync(join(bin, "spark")), readFileSync(join(core, fast ? "hop-fast" : "hop")));
        for (const file of fullFiles) assert.ok(existsSync(file), file);
      }
      writeFixtureFile(helper, "throw Error('broken analyzer')");
      assert.match(buildApp(undefined, true, true).stderr, /Spark treeshake analysis failed/);
      success(buildApp("releaseSmall", false, true));
      assert.deepEqual(readFileSync(join(bin, "spark")), readFileSync(join(core, "hop-ui")));
      // Without opt-in neither this script nor its error should affect builds.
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
