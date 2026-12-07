// 1つの定期実行の中で複数の独立した処理を回すときに、先の処理の失敗で
// 後ろの処理まで止まらないようにする。
//
// `sendReminders`は単発予定・毎年の繰り返し予定・記念日の3処理を順に回す。
// 単純に`await`を並べると、最初の処理が例外（Firestoreの一時障害や1件の
// 不正データ）で落ちた時点で残りは実行されず、その周期は繰り返し予定や
// 記念日のリマインダーが一切届かない。全ての処理を実行し、失敗は
// onErrorへ渡したうえで、最後に1件でも失敗があれば投げ直して
// 関数の実行自体は失敗として記録する（失敗を握りつぶさない）。
export async function runAllSteps(
  steps: ReadonlyArray<{ name: string; run: () => Promise<void> }>,
  onError: (name: string, err: unknown) => void,
): Promise<void> {
  const failed: string[] = [];
  let firstError: unknown;
  for (const step of steps) {
    try {
      await step.run();
    } catch (err) {
      if (failed.length === 0) firstError = err;
      failed.push(step.name);
      onError(step.name, err);
    }
  }
  if (failed.length > 0) {
    throw firstError instanceof Error
      ? firstError
      : new Error(`失敗した処理: ${failed.join(", ")}`);
  }
}
