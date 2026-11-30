/** Payload built by budget_alerts.payload() in sql/002_dispatcher.sql. */
export interface BudgetAlert {
  outbox_id: number;
  key_alias: string | null;
  user_id: string | null;
  user_email: string | null;
  threshold_pct: number;
  spend: number;
  max_budget: number;
  period_key: string;
}

export interface Config {
  /** Always copied; used as the primary recipient when the key has no owner email. */
  ccEmails: string[];
}

type Logger = (line: string) => void;

export function configFromEnv(env: NodeJS.ProcessEnv): Config {
  return {
    ccEmails: (env.CC_EMAILS ?? "").split(",").map((e) => e.trim()).filter(Boolean),
  };
}

export function parseAlert(event: unknown): BudgetAlert {
  const e = event as Partial<BudgetAlert> | null;
  if (
    !e ||
    typeof e.outbox_id !== "number" ||
    typeof e.threshold_pct !== "number" ||
    typeof e.spend !== "number" ||
    typeof e.max_budget !== "number"
  ) {
    throw new Error(`Invalid budget alert payload: ${JSON.stringify(event)}`);
  }
  return {
    outbox_id: e.outbox_id,
    key_alias: e.key_alias ?? null,
    user_id: e.user_id ?? null,
    user_email: e.user_email ?? null,
    threshold_pct: e.threshold_pct,
    spend: e.spend,
    max_budget: e.max_budget,
    period_key: e.period_key ?? "none",
  };
}

const usd = (n: number) => `$${n.toFixed(2)}`;

export function renderEmail(alert: BudgetAlert): { subject: string; text: string } {
  const key = alert.key_alias ?? "Your LiteLLM key";
  const remaining = Math.max(alert.max_budget - alert.spend, 0);
  const resets =
    alert.period_key !== "none" ? ` The budget resets at ${alert.period_key} UTC.` : "";

  return {
    subject: `${key} has used ${alert.threshold_pct}% of its budget`,
    text:
      `${key} has spent ${usd(alert.spend)} of its ${usd(alert.max_budget)} budget ` +
      `(${alert.threshold_pct}% threshold reached). ${usd(remaining)} remains.${resets} ` +
      `Requests are rejected once the budget is exhausted.`,
  };
}

/**
 * Log-only for now: writes the email that would be sent to CloudWatch Logs.
 * Swapping `log` for an SES SendEmail call is the only change needed to go live.
 */
export function createHandler(config: Config, log: Logger = console.log) {
  return async (event: unknown): Promise<void> => {
    const alert = parseAlert(event);
    const to = alert.user_email ? [alert.user_email] : config.ccEmails;
    const cc = alert.user_email ? config.ccEmails : [];

    if (to.length === 0) {
      console.warn(JSON.stringify({ msg: "no recipient", outboxId: alert.outbox_id, keyAlias: alert.key_alias }));
      return;
    }

    const { subject, text } = renderEmail(alert);
    log(
      JSON.stringify({
        msg: "budget alert (log-only, no email sent)",
        outboxId: alert.outbox_id,
        thresholdPct: alert.threshold_pct,
        to,
        cc,
        subject,
        text,
      }),
    );
  };
}
