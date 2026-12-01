import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { classify, Config, Email, parseEvent } from "../src/alert";
import { createHandler, DedupStore, Deps, processMessage } from "../src/process";

// Fixtures are real webhook bodies captured from LiteLLM in Part 1 of the lab.
const fixture = (name: string) =>
  readFileSync(join(__dirname, "../../test/fixtures", `${name}.json`), "utf8");

const config: Config = { senderEmail: "alerts@example.com", ccEmails: ["lead@example.com"], dedupTtlSeconds: 86400 };

function fakes(overrides: Partial<Deps> = {}) {
  const claimed = new Set<string>();
  const sent: Email[] = [];
  const store: DedupStore = {
    async claim(key) {
      if (claimed.has(key)) return false;
      claimed.add(key);
      return true;
    },
    async release(key) {
      claimed.delete(key);
    },
  };
  const deps: Deps = {
    config,
    store,
    mailer: { async send(e) { sent.push(e); } },
    log: () => {},
    ...overrides,
  };
  return { deps, sent, claimed };
}

test("soft budget crossed: emails the owner, CCs the lead", async () => {
  const { deps, sent } = fakes();
  assert.equal(await processMessage(fixture("alice-soft-budget-crossed"), deps), "sent");
  assert.deepEqual(sent[0].to, ["alice@example.com"]);
  assert.deepEqual(sent[0].cc, ["lead@example.com"]);
  assert.equal(sent[0].subject, "alice-dev passed its soft budget of $0.50");
  assert.match(sent[0].text, /\$0\.50 of its \$1\.00 budget \(50%\)/);
});

test("threshold crossed (85%) and budget exhausted render their own subjects", async () => {
  const { deps, sent } = fakes();
  await processMessage(fixture("bob-threshold-crossed-85"), deps);
  await processMessage(fixture("bob-budget-crossed"), deps);
  assert.deepEqual(sent.map((e) => e.subject), [
    "bob-nosoft has used 86% of its budget",
    "bob-nosoft has exhausted its budget",
  ]);
});

test("projected-limit forecasts are ignored, including the one named budget_crossed", async () => {
  const { deps, sent } = fakes();
  assert.equal(await processMessage(fixture("alice-projected-limit-exceeded"), deps), "ignored");
  assert.equal(await processMessage(fixture("alice-projected-as-budget-crossed"), deps), "ignored");
  assert.equal(sent.length, 0);
});

test("a replayed webhook is sent once", async () => {
  const { deps, sent } = fakes();
  const body = fixture("alice-soft-budget-crossed");
  assert.equal(await processMessage(body, deps), "sent");
  assert.equal(await processMessage(body, deps), "duplicate");
  assert.equal(sent.length, 1);
});

test("raising the budget re-arms the alert", async () => {
  const { deps, sent } = fakes();
  const e = JSON.parse(fixture("alice-soft-budget-crossed"));
  await processMessage(JSON.stringify(e), deps);
  await processMessage(JSON.stringify({ ...e, soft_budget: 2, spend: 2.1 }), deps);
  assert.equal(sent.length, 2);
});

test("a failed send releases the dedup key so the retry can send", async () => {
  let fail = true;
  const { deps, sent } = fakes();
  const flaky: Deps = {
    ...deps,
    mailer: {
      async send(e) {
        if (fail) throw new Error("SES throttled");
        sent.push(e);
      },
    },
  };
  const body = fixture("alice-soft-budget-crossed");
  await assert.rejects(processMessage(body, flaky), /SES throttled/);
  fail = false;
  assert.equal(await processMessage(body, flaky), "sent");
  assert.equal(sent.length, 1);
});

test("no owner email: falls back to the CC list; no CC list: nobody to send to", async () => {
  const e = { ...JSON.parse(fixture("bob-budget-crossed")), user_email: null };
  const { deps, sent } = fakes();
  await processMessage(JSON.stringify(e), deps);
  assert.deepEqual(sent[0].to, ["lead@example.com"]);

  const { deps: noCc } = fakes({ config: { ...config, ccEmails: [] } });
  assert.equal(await processMessage(JSON.stringify(e), noCc), "no-recipient");
});

test("log-only mode (no SENDER_EMAIL) never calls SES", async () => {
  const { deps, sent } = fakes({ config: { ...config, senderEmail: "" } });
  assert.equal(await processMessage(fixture("alice-soft-budget-crossed"), deps), "logged");
  assert.equal(sent.length, 0);
});

test("non-key events and unknown events are ignored", () => {
  const e = parseEvent(fixture("bob-budget-crossed"));
  assert.ok("skip" in classify({ ...e, event_group: "team" }));
  assert.ok("skip" in classify({ ...e, event: "key_created" }));
});

test("handler reports only the failed record back to SQS", async () => {
  const { deps } = fakes();
  const handler = createHandler(deps);
  const res = await handler({
    Records: [
      { messageId: "ok", body: fixture("alice-soft-budget-crossed") },
      { messageId: "bad", body: "not json" },
    ],
  });
  assert.deepEqual(res.batchItemFailures, [{ itemIdentifier: "bad" }]);
});
