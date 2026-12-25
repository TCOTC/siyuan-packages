import * as assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, readdirSync, statSync, symlinkSync } from "node:fs";
import { join } from "node:path";
import { it } from "vitest";
import { addPackage, createRepo, json } from "./__fixtures__/repo.ts";
import { cleanOutput } from "./pack.ts";

it("主题清理保留目录本身，删除过期文件和子目录", () => {
  const repo = createRepo();
  try {
    repo.write("dist/Probe/.stale", "");
    repo.write("dist/Probe/assets/old.svg", "");
    const out = join(repo.root, "dist/Probe");
    const before = statSync(out, { bigint: true });
    cleanOutput(out, "theme");
    assert.equal(statSync(out, { bigint: true }).ino, before.ino);
    assert.deepEqual(readdirSync(out), []);
  } finally {
    repo.cleanup();
  }
});

it("主题输出路径本身是链接时，不清空它指向的目录", () => {
  const repo = createRepo();
  try {
    repo.write("target/keep.txt", "keep");
    repo.mkdir("dist");
    const out = join(repo.root, "dist/Probe");
    symlinkSync(join(repo.root, "target"), out, process.platform === "win32" ? "junction" : "dir");
    cleanOutput(out, "theme");
    assert.equal(existsSync(out), false);
    assert.equal(readFileSync(join(repo.root, "target/keep.txt"), "utf8"), "keep");
  } finally {
    repo.cleanup();
  }
});

it("sync 和 build 在同一主题目录中先写清单和资源，最后写 theme.css", () => {
  const repo = createRepo();
  try {
    const dir = addPackage(repo, "theme", "Probe");
    repo.write(`${dir}/styles/index.scss`, ":root { --probe: 1; }");
    repo.write(`${dir}/extra.txt`, "extra");
    repo.write(`${dir}/build.config.ts`, 'export default { copy: ["extra.txt"] };');
    repo.mkdir("workspace/data");
    repo.write("siyuan.config.json", json({ workspace: join(repo.root, "workspace") }));
    const out = join(repo.root, "dist/Probe");
    const linked = join(repo.root, "workspace/data/themes/Probe");
    const stat = (file: string) => statSync(join(linked, file), { bigint: true });
    let directoryId: bigint | undefined;
    for (const command of ["sync", "build"]) {
      execFileSync(process.execPath, [join(import.meta.dirname, "cli.ts"), command], { cwd: join(repo.root, dir), windowsHide: true });
      directoryId ??= statSync(out, { bigint: true }).ino;
      assert.equal(stat(".").ino, directoryId);
      const css = stat("theme.css");
      for (const file of ["theme.json", "README.md", "extra.txt"]) {
        assert.ok(css.mtimeNs >= stat(file).mtimeNs, `${command}: ${file}`);
      }
      assert.equal(existsSync(join(linked, "theme.css.map")), command === "sync");
    }
  } finally {
    repo.cleanup();
  }
}, 15000);
