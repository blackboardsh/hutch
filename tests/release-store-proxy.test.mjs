import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");

test("release downloads route through HTTP_PROXY, HTTPS_PROXY and ALL_PROXY", { timeout: 300_000 }, async () => {
  const directory = await mkdtemp(join(tmpdir(), "hutch-proxy-"));
  const binary = join(directory, process.platform === "win32" ? "probe.exe" : "probe");
  const zig = process.env.HUTCH_TEST_ZIG || join(root, "vendors/zig", process.platform === "win32" ? "zig.exe" : "zig");
  try {
    const build = spawnSync(zig, ["build-exe", "-O", "ReleaseSafe", "-lc", "-mcpu=baseline", "--dep", "release_store",
      `-Mroot=${join(root, "tests/release-store-proxy-probe.zig")}`,
      `-Mrelease_store=${join(root, "src/release_store.zig")}`, `-femit-bin=${binary}`],
    { cwd: root, encoding: "utf8", windowsHide: true, timeout: 240_000 });
    assert.ifError(build.error);
    assert.equal(build.status, 0, build.stderr);
    for (const variable of ["HTTP_PROXY", "ALL_PROXY", "HTTPS_PROXY"]) {
      const requests = [];
      const sockets = new Set();
      const payload = `response through ${variable}`;
      const server = createServer(socket => {
        sockets.add(socket);
        socket.on("error", () => {});
        socket.on("close", () => sockets.delete(socket));
        let buffer = "";
        socket.on("data", data => {
          buffer += data.toString("utf8");
          while (!socket.writableEnded) {
            const end = buffer.indexOf("\r\n\r\n");
            if (end < 0) return;
            const head = buffer.slice(0, end);
            buffer = buffer.slice(end + 4);
            requests.push(head.split("\r\n")[0]);
            if (head.startsWith("CONNECT ")) {
              // HTTPS routing is proven before TLS. Reject the tunnel locally;
              // this test deliberately changes no trust store and contacts no
              // real server. HTTP cases exercise a complete tunneled download.
              if (variable === "HTTPS_PROXY") socket.end("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
              else socket.write("HTTP/1.1 200 Connection Established\r\n\r\n");
            } else if (variable === "HTTPS_PROXY") {
              // Some proxy implementations retry an absolute-form request when
              // CONNECT is rejected. Keep that fallback local and unsuccessful.
              socket.end("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            } else {
              socket.end(`HTTP/1.1 200 OK\r\nContent-Length: ${Buffer.byteLength(payload)}\r\nConnection: close\r\n\r\n${payload}`);
            }
          }
        });
      });
      try {
        await new Promise((resolve, reject) => {
          server.once("error", reject);
          server.listen(0, "127.0.0.1", resolve);
        });
        const env = Object.fromEntries(Object.entries(process.env).filter(([name]) => !/^(http|https|all|no)_proxy$/i.test(name)));
        env[variable] = `http://127.0.0.1:${server.address().port}`;
        const scheme = variable === "HTTPS_PROXY" ? "https" : "http";
        const output = join(directory, `${variable}.txt`);
        const child = spawn(binary, [`${scheme}://hutch-proxy.invalid/fixture`, output], {
          env, windowsHide: true, stdio: ["ignore", "ignore", "pipe"], timeout: 10_000,
        });
        let stderr = "";
        child.stderr.on("data", data => stderr += data);
        const { code, signal } = await new Promise((resolve, reject) => {
          child.once("error", reject);
          child.once("close", (code, signal) => resolve({ code, signal }));
        });
        assert.equal(child.killed, false, `${variable} probe timed out: ${stderr}`);
        assert.equal(signal, null, `${variable} probe terminated by ${signal}: ${stderr}`);
        assert.notEqual(code, null, `${variable} probe did not exit normally: ${stderr}`);
        assert.ok(requests.some(line => line.startsWith("CONNECT hutch-proxy.invalid:")), `${variable} was not used: ${stderr}`);
        if (variable === "HTTPS_PROXY") assert.notEqual(code, 0);
        else {
          assert.equal(code, 0, stderr);
          assert.equal(await readFile(output, "utf8"), payload);
          assert.ok(requests.some(line => line.startsWith("GET /fixture ")));
        }
      } finally {
        for (const socket of sockets) socket.destroy();
        if (server.listening) await new Promise(resolve => server.close(resolve));
      }
    }
  } finally {
    await rm(directory, { recursive: true, force: true });
  }
});
