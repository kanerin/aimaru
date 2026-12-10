import assert from "node:assert/strict";
import { describe, it } from "node:test";

import { runAllSteps } from "./run_steps";

describe("runAllSteps", () => {
  it("すべて成功すれば順番に実行し、onErrorは呼ばない", async () => {
    const order: string[] = [];
    const errors: string[] = [];
    await runAllSteps(
      [
        { name: "a", run: async () => void order.push("a") },
        { name: "b", run: async () => void order.push("b") },
      ],
      (name) => errors.push(name),
    );
    assert.deepEqual(order, ["a", "b"]);
    assert.deepEqual(errors, []);
  });

  it("先の処理が失敗しても後ろの処理は実行され、最後に失敗を投げ直す", async () => {
    const order: string[] = [];
    const errors: string[] = [];
    await assert.rejects(
      runAllSteps(
        [
          { name: "a", run: async () => { throw new Error("boom"); } },
          { name: "b", run: async () => void order.push("b") },
          { name: "c", run: async () => void order.push("c") },
        ],
        (name) => errors.push(name),
      ),
      /boom/,
    );
    assert.deepEqual(order, ["b", "c"]);
    assert.deepEqual(errors, ["a"]);
  });

  it("複数失敗したときは全てonErrorへ渡し、最初の失敗を投げる", async () => {
    const errors: string[] = [];
    await assert.rejects(
      runAllSteps(
        [
          { name: "a", run: async () => { throw new Error("first"); } },
          { name: "b", run: async () => { throw new Error("second"); } },
        ],
        (name) => errors.push(name),
      ),
      /first/,
    );
    assert.deepEqual(errors, ["a", "b"]);
  });

  it("Error以外が投げられても失敗した処理名つきで投げ直す", async () => {
    await assert.rejects(
      runAllSteps(
        [{ name: "a", run: async () => { throw "str"; } }],
        () => {},
      ),
      /a/,
    );
  });
});

describe("runAllSteps（カップルごとの読み出しのような動的な処理列）", () => {
  it("途中の1件が失敗しても他は実行され、失敗した処理名だけがonErrorに渡る", async () => {
    const done: string[] = [];
    const errors: string[] = [];
    const steps = ["c1", "c2", "c3"].map((id) => ({
      name: `カップル ${id}`,
      run: async () => {
        if (id === "c2") throw new Error("bad data");
        done.push(id);
      },
    }));
    await assert.rejects(runAllSteps(steps, (name) => errors.push(name)), /bad data/);
    assert.deepEqual(done, ["c1", "c3"]);
    assert.deepEqual(errors, ["カップル c2"]);
  });
});

describe("runAllSteps（予定ごとのリマインダー処理）", () => {
  it("先頭の予定の書き込みが失敗しても、後続の予定は処理され、早期returnもその予定だけで終わる", async () => {
    const processed: string[] = [];
    const errors: string[] = [];
    const docs = [
      { id: "e1", skip: false, fail: true },
      { id: "e2", skip: true, fail: false },
      { id: "e3", skip: false, fail: false },
    ];
    const steps = docs.map((d) => ({
      name: `単発予定 ${d.id}`,
      run: async () => {
        if (d.skip) return; // 元のループの`continue`に相当
        if (d.fail) throw new Error("update failed");
        processed.push(d.id);
      },
    }));
    await assert.rejects(runAllSteps(steps, (name) => errors.push(name)), /update failed/);
    assert.deepEqual(processed, ["e3"]);
    assert.deepEqual(errors, ["単発予定 e1"]);
  });
});
