/**
 * The JSON LiteLLM POSTs to WEBHOOK_URL (WebhookEvent in
 * litellm/types/integrations/slack_alerting.py). Every field is always present,
 * null when unset. `token` is the hashed key, never the sk-... secret.
 */
export interface WebhookEvent {
  event: string;
  event_group: string | null;
  event_message: string | null;
  spend: number;
  max_budget: number | null;
  soft_budget: number | null;
  token: string | null;
  key_alias: string | null;
  user_id: string | null;
  user_email: string | null;
  team_id: string | null;
  projected_spend: number | null;
  projected_exceeded_date: string | null;
}

/** The three key-budget alerts we email about. */
export type AlertKind = "soft_budget" | "threshold" | "exhausted";

export interface Alert {
  kind: AlertKind;
  token: string;
  keyAlias: string | null;
  userEmail: string | null;
  spend: number;
  maxBudget: number | null;
  softBudget: number | null;
}

export type Classified = { alert: Alert } | { skip: string };

export interface Email {
  from: string;
  to: string[];
  cc: string[];
  subject: string;
  text: string;
}

export interface Config {
  /** Empty = log-only: render the email and write it to CloudWatch Logs. */
  senderEmail: string;
  /** Always copied; used as the primary recipient when the key has no owner email. */
  ccEmails: string[];
  /** How long a (key, alert, budget) stays deduplicated. */
  dedupTtlSeconds: number;
}

export function configFromEnv(env: NodeJS.ProcessEnv): Config {
  return {
    senderEmail: (env.SENDER_EMAIL ?? "").trim(),
    ccEmails: (env.CC_EMAILS ?? "").split(",").map((e) => e.trim()).filter(Boolean),
    dedupTtlSeconds: Number(env.DEDUP_TTL_SECONDS ?? 86400),
  };
}

export function parseEvent(body: string): WebhookEvent {
  let e: Partial<WebhookEvent> | null;
  try {
    e = JSON.parse(body);
  } catch {
    throw new Error(`Webhook body is not JSON: ${body.slice(0, 200)}`);
  }
  if (!e || typeof e.event !== "string" || typeof e.spend !== "number") {
    throw new Error(`Invalid LiteLLM webhook event: ${body.slice(0, 200)}`);
  }
  return {
    event: e.event,
    event_group: e.event_group ?? null,
    event_message: e.event_message ?? null,
    spend: e.spend,
    max_budget: e.max_budget ?? null,
    soft_budget: e.soft_budget ?? null,
    token: e.token ?? null,
    key_alias: e.key_alias ?? null,
    user_id: e.user_id ?? null,
    user_email: e.user_email ?? null,
    team_id: e.team_id ?? null,
    projected_spend: e.projected_spend ?? null,
    projected_exceeded_date: e.projected_exceeded_date ?? null,
  };
}

/**
 * Maps a LiteLLM event to one of our alerts, or explains why it's ignored.
 *
 * Projected-limit alerts are skipped: LiteLLM sends them with max_budget set to
 * the soft budget and no user_email, sometimes under the name "budget_crossed",
 * so they're recognised by projected_spend rather than by name.
 */
export function classify(e: WebhookEvent): Classified {
  if (e.event_group !== "key") return { skip: `event_group ${e.event_group} (only key budgets are handled)` };
  if (!e.token) return { skip: "no key token" };
  if (e.event === "projected_limit_exceeded" || e.projected_spend !== null) {
    return { skip: "projected-limit forecast" };
  }

  const kinds: Record<string, AlertKind> = {
    soft_budget_crossed: "soft_budget",
    threshold_crossed: "threshold",
    budget_crossed: "exhausted",
  };
  const kind = kinds[e.event];
  if (!kind) return { skip: `event ${e.event}` };

  return {
    alert: {
      kind,
      token: e.token,
      keyAlias: e.key_alias,
      userEmail: e.user_email,
      spend: e.spend,
      maxBudget: e.max_budget,
      softBudget: e.soft_budget,
    },
  };
}

/**
 * One email per key, alert kind and budget value. Including the budget means
 * raising a key's budget re-arms its alerts.
 */
export function dedupKey(a: Alert): string {
  const budget = a.kind === "soft_budget" ? a.softBudget : a.maxBudget;
  return `${a.token}#${a.kind}#${budget ?? "none"}`;
}

export function recipients(a: Alert, config: Config): { to: string[]; cc: string[] } {
  return a.userEmail
    ? { to: [a.userEmail], cc: config.ccEmails.filter((e) => e !== a.userEmail) }
    : { to: config.ccEmails, cc: [] };
}

const usd = (n: number) => `$${n.toFixed(2)}`;

export function renderEmail(a: Alert): { subject: string; text: string } {
  const key = a.keyAlias ?? "Your LiteLLM key";
  const pct = a.maxBudget ? Math.floor((a.spend / a.maxBudget) * 100) : null;
  const of = a.maxBudget ? ` of its ${usd(a.maxBudget)} budget` : "";
  const used = pct !== null ? ` (${pct}%)` : "";
  const remaining = a.maxBudget ? ` ${usd(Math.max(a.maxBudget - a.spend, 0))} remains.` : "";

  switch (a.kind) {
    case "soft_budget":
      return {
        subject: `${key} passed its soft budget of ${usd(a.softBudget ?? 0)}`,
        text:
          `${key} has spent ${usd(a.spend)}${of}${used}, passing its soft budget of ` +
          `${usd(a.softBudget ?? 0)}.${remaining} Requests keep working until the budget is exhausted.`,
      };
    case "threshold":
      return {
        subject: `${key} has used ${pct !== null ? `${pct}%` : "most"} of its budget`,
        text:
          `${key} has spent ${usd(a.spend)}${of}${used}.${remaining} ` +
          `Requests are rejected once the budget is exhausted.`,
      };
    case "exhausted":
      return {
        subject: `${key} has exhausted its budget`,
        text:
          `${key} has spent ${usd(a.spend)}${of}. Its requests are now rejected ` +
          `until the budget is raised or resets.`,
      };
  }
}

/** Builds the email for an alert, or null when there's nobody to send it to. */
export function buildEmail(a: Alert, config: Config): Email | null {
  const { to, cc } = recipients(a, config);
  if (to.length === 0) return null;
  return { from: config.senderEmail, to, cc, ...renderEmail(a) };
}
