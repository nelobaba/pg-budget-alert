import { ConditionalCheckFailedException, DynamoDBClient, DeleteItemCommand, PutItemCommand } from "@aws-sdk/client-dynamodb";
import { SESv2Client, SendEmailCommand } from "@aws-sdk/client-sesv2";
import { configFromEnv } from "./alert";
import { createHandler, DedupStore, Mailer } from "./process";

// Triggered by the SQS queue that API Gateway writes LiteLLM's webhooks into.
// The AWS SDK v3 ships with the nodejs22.x runtime, so nothing is bundled.

const dynamo = new DynamoDBClient({});
const ses = new SESv2Client({});
const table = process.env.DEDUP_TABLE!;

const store: DedupStore = {
  async claim(key, ttlSeconds) {
    try {
      await dynamo.send(
        new PutItemCommand({
          TableName: table,
          Item: {
            pk: { S: key },
            expires_at: { N: String(Math.floor(Date.now() / 1000) + ttlSeconds) },
          },
          // DynamoDB TTL deletes lazily, so treat expired items as absent.
          ConditionExpression: "attribute_not_exists(pk) OR expires_at < :now",
          ExpressionAttributeValues: { ":now": { N: String(Math.floor(Date.now() / 1000)) } },
        }),
      );
      return true;
    } catch (err) {
      if (err instanceof ConditionalCheckFailedException) return false;
      throw err;
    }
  },
  async release(key) {
    await dynamo.send(new DeleteItemCommand({ TableName: table, Key: { pk: { S: key } } }));
  },
};

const mailer: Mailer = {
  async send(email) {
    await ses.send(
      new SendEmailCommand({
        FromEmailAddress: email.from,
        Destination: { ToAddresses: email.to, CcAddresses: email.cc },
        Content: { Simple: { Subject: { Data: email.subject }, Body: { Text: { Data: email.text } } } },
      }),
    );
  },
};

export const handler = createHandler({ config: configFromEnv(process.env), store, mailer });
