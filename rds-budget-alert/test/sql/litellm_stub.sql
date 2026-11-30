-- Minimal subset of LiteLLM's Prisma schema (litellm/proxy/schema.prisma) that the
-- trigger depends on. Column names and types match what Prisma generates.

CREATE TABLE public."LiteLLM_UserTable" (
  user_id    text PRIMARY KEY,
  user_email text
);

CREATE TABLE public."LiteLLM_VerificationToken" (
  token           text PRIMARY KEY,
  key_alias       text,
  user_id         text,
  spend           double precision NOT NULL DEFAULT 0,
  max_budget      double precision,
  budget_duration text,
  budget_reset_at timestamp(3)
);
