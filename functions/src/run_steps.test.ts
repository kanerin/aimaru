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
