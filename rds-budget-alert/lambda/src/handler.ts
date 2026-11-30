import { configFromEnv, createHandler } from "./alert";

// Invoked asynchronously by budget_alerts.dispatch() via aws_lambda.invoke(..., 'Event').
export const handler = createHandler(configFromEnv(process.env));
