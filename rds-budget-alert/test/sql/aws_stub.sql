-- Local stand-ins for the RDS aws_commons / aws_lambda extensions, with the same
-- signatures. Invocations are recorded in aws_lambda.invocations instead of
-- calling AWS. `SET aws_stub.fail = 'on'` makes invoke raise, like a network error.

CREATE SCHEMA aws_commons;
CREATE TYPE aws_commons._lambda_function_arn_1 AS (function_name text, region text);

CREATE FUNCTION aws_commons.create_lambda_function_arn(function_name text, region text DEFAULT NULL)
RETURNS aws_commons._lambda_function_arn_1
LANGUAGE sql IMMUTABLE
AS $$ SELECT ROW(function_name, region)::aws_commons._lambda_function_arn_1 $$;

CREATE SCHEMA aws_lambda;
CREATE TABLE aws_lambda.invocations (
  id              bigserial PRIMARY KEY,
  function_name   text,
  payload         json,
  invocation_type text
);

CREATE FUNCTION aws_lambda.invoke(
  IN  function_name    aws_commons._lambda_function_arn_1,
  IN  payload_in       json,  -- named `payload` on RDS; callers pass it positionally
  IN  invocation_type  text DEFAULT 'RequestResponse',
  IN  log_type         text DEFAULT 'None',
  IN  context          json DEFAULT NULL,
  IN  qualifier        varchar(128) DEFAULT NULL,
  OUT status_code      int,
  OUT payload          json,
  OUT executed_version text,
  OUT log_result       text)
LANGUAGE plpgsql
AS $$
BEGIN
  IF current_setting('aws_stub.fail', true) = 'on' THEN
    RAISE EXCEPTION 'stub: could not connect to Lambda endpoint';
  END IF;
  INSERT INTO aws_lambda.invocations (function_name, payload, invocation_type)
  VALUES ((function_name).function_name, payload_in, invocation_type);
  status_code := CASE WHEN invocation_type = 'Event' THEN 202 ELSE 200 END;
  payload := NULL;
END;
$$;
