import { test } from "node:test";
import assert from "node:assert/strict";
import { BudgetAlert, configFromEnv, createHandler, parseAlert, renderEmail } from "../src/alert";

const alert: BudgetAlert = {
  outbox_id: 7,
  key_alias: "alice-dev",
  user_id: "alice",
  user_email: "alice@example.com",
  threshold_pct: 50,
  spend: 50.123,
  max_budget: 100,
  period_key: "2026-12-01 00:00:00",
};

const config = { ccEmails: ["lead@example.com"] };

function capture() {
  const lines: Record<string, unknown>[] = [];
  return { lines, log: (line: string) => lines.push(JSON.parse(line)) };
}

test("logs the email for the owner with configured CC", async () => {
  const out = capture();
  await createHandler(config, out.log)(alert);

  assert.equal(out.lines.length, 1);
  assert.deepEqual(out.lines[0].to, ["alice@example.com"]);
  assert.deepEqual(out.lines[0].cc, ["lead@example.com"]);
  assert.equal(out.lines[0].subject, "alice-dev has used 50% of its budget");
  assert.equal(out.lines[0].outboxId, 7);
});

test("falls back to CC list when the key has no owner email", async () => {
  const out = capture();
  await createHandler(config, out.log)({ ...alert, user_email: null });

  assert.deepEqual(out.lines[0].to, ["lead@example.com"]);
  assert.deepEqual(out.lines[0].cc, []);
});

test("skips without error when there is no recipient at all", async () => {
  const out = capture();
  await createHandler({ ccEmails: [] }, out.log)({ ...alert, user_email: null });
  assert.equal(out.lines.length, 0);
});

test("rejects malformed payloads so Lambda retries / dead-letters them", async () => {
  assert.throws(() => parseAlert({ outbox_id: 1 }), /Invalid budget alert payload/);
  assert.throws(() => parseAlert(null), /Invalid budget alert payload/);
  await assert.rejects(createHandler(config, () => {})({ bad: true }), /Invalid budget alert payload/);
});

test("renders amounts, remaining budget and reset time", () => {
  const { text } = renderEmail(alert);
  assert.match(text, /spent \$50\.12 of its \$100\.00 budget/);
  assert.match(text, /\$49\.88 remains/);
  assert.match(text, /resets at 2026-12-01 00:00:00 UTC/);
});

test("omits reset sentence when the key has no budget period", () => {
  assert.ok(!renderEmail({ ...alert, period_key: "none" }).text.includes("resets"));
});

test("configFromEnv parses CC list", () => {
  assert.deepEqual(configFromEnv({}).ccEmails, []);
  assert.deepEqual(configFromEnv({ CC_EMAILS: " b@x.com, ,c@x.com" }).ccEmails, ["b@x.com", "c@x.com"]);
});
