import { buildEmail, classify, Config, dedupKey, Email, parseEvent } from "./alert";

/** Claims a dedup key. Resolves false if it was already claimed (a duplicate). */
export interface DedupStore {
  claim(key: string, ttlSeconds: number): Promise<boolean>;
  release(key: string): Promise<void>;
}

export interface Mailer {
  send(email: Email): Promise<void>;
}

/** Minimal shape of the SQS event Lambda receives (aws-lambda SQSEvent). */
export interface SqsEvent {
  Records: { messageId: string; body: string }[];
}

export interface BatchResponse {
  batchItemFailures: { itemIdentifier: string }[];
}

type Logger = (line: string) => void;

export interface Deps {
  config: Config;
  store: DedupStore;
  mailer: Mailer;
  log?: Logger;
}

/**
 * Handles one webhook body. Throws to make SQS redeliver it (and, after
 * maxReceiveCount attempts, move it to the DLQ).
 */
export async function processMessage(body: string, deps: Deps): Promise<string> {
  const { config, store, mailer, log = console.log } = deps;
  const event = parseEvent(body);
  const result = classify(event);

  if ("skip" in result) {
    log(JSON.stringify({ msg: "ignored", reason: result.skip, event: event.event, keyAlias: event.key_alias }));
    return "ignored";
  }

  const alert = result.alert;
  const email = buildEmail(alert, config);
  if (!email) {
    console.warn(JSON.stringify({ msg: "no recipient", kind: alert.kind, keyAlias: alert.keyAlias }));
    return "no-recipient";
  }

  // LiteLLM dedups only in memory per replica, so every replica and every
  // restart can resend the same alert. The conditional write makes it once.
  const key = dedupKey(alert);
  if (!(await store.claim(key, config.dedupTtlSeconds))) {
    log(JSON.stringify({ msg: "duplicate, skipped", kind: alert.kind, keyAlias: alert.keyAlias }));
    return "duplicate";
  }

  try {
    if (config.senderEmail) {
      await mailer.send(email);
      log(JSON.stringify({ msg: "email sent", kind: alert.kind, keyAlias: alert.keyAlias, to: email.to, cc: email.cc, subject: email.subject }));
      return "sent";
    }
    log(JSON.stringify({ msg: "budget alert (log-only, no email sent)", kind: alert.kind, ...email }));
    return "logged";
  } catch (err) {
    await store.release(key); // let the retry send it
    throw err;
  }
}

export function createHandler(deps: Deps) {
  return async (event: SqsEvent): Promise<BatchResponse> => {
    const batchItemFailures: BatchResponse["batchItemFailures"] = [];
    for (const record of event.Records) {
      try {
        await processMessage(record.body, deps);
      } catch (err) {
        console.error(JSON.stringify({ msg: "failed", messageId: record.messageId, error: String(err) }));
        batchItemFailures.push({ itemIdentifier: record.messageId });
      }
    }
    return { batchItemFailures };
  };
}
