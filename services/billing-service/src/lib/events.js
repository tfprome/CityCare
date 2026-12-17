// RabbitMQ helper: one topic exchange ("hcm.events") shared by every service.
// Publishers emit domain events; each consumer owns a durable queue bound to the keys it cares about.
const amqp = require('amqplib');
const { isShuttingDown } = require('./shutdown');
const { log, currentRequestId, runWithRequestId } = require('./logger');
const { eventsPublished, eventsConsumed } = require('./metrics');

const EXCHANGE = 'hcm.events';
let connection = null;
let channel = null;

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function connect(url, retries = 30) {
  for (let attempt = 1; attempt <= retries; attempt++) {
    try {
      const conn = await amqp.connect(url);
      conn.on('close', () => {
        // Closed by us during a graceful shutdown: expected, not an error.
        if (isShuttingDown()) return log.info('[events] RabbitMQ connection closed');
        // Lost unexpectedly: let the container orchestrator restart us with a clean connection.
        log.error('[events] RabbitMQ connection closed, exiting');
        process.exit(1);
      });
      connection = conn;
      channel = await conn.createChannel();
      await channel.assertExchange(EXCHANGE, 'topic', { durable: true });
      log.info('[events] connected to RabbitMQ');
      return channel;
    } catch (err) {
      log.warn(`[events] RabbitMQ not ready (${attempt}/${retries}): ${err.message}`);
      await sleep(2000);
    }
  }
  throw new Error('Could not connect to RabbitMQ');
}

function publish(routingKey, data) {
  if (!channel) {
    log.error(`[events] cannot publish ${routingKey}: not connected`);
    return false;
  }
  const message = { event: routingKey, occurredAt: new Date().toISOString(), data };
  log.info(`[events] -> ${routingKey}`, { routing_key: routingKey });
  eventsPublished.inc({ routing_key: routingKey });
  // The request id travels in a header, so the consumer's logs carry the id of the request that
  // caused the event.
  const requestId = currentRequestId();
  return channel.publish(EXCHANGE, routingKey, Buffer.from(JSON.stringify(message)), {
    persistent: true,
    contentType: 'application/json',
    headers: requestId ? { 'x-request-id': requestId } : {},
  });
}

async function subscribe(queue, routingKeys, handler) {
  const ch = channel; // this consumer's channel, even after close() clears the module variable
  await ch.assertQueue(queue, { durable: true });
  for (const key of routingKeys) await ch.bindQueue(queue, EXCHANGE, key);
  await ch.prefetch(10);
  await ch.consume(queue, (msg) => {
    if (!msg) return;
    const key = msg.fields.routingKey;
    // Handle the message under the publisher's request id (a new one if it sent none).
    return runWithRequestId(msg.properties.headers?.['x-request-id'], async () => {
      try {
        const body = JSON.parse(msg.content.toString());
        log.info(`[events] <- ${key}`, { routing_key: key });
        await handler(body.data, key);
        ch.ack(msg);
        eventsConsumed.inc({ routing_key: key, result: 'ok' });
      } catch (err) {
        // Channel closed by a shutdown while the handler ran: RabbitMQ redelivers the message.
        if (isShuttingDown()) return;
        // Retry once, then drop to avoid poison-message loops.
        const retry = !msg.fields.redelivered;
        log.error(`[events] handler failed for ${key}: ${err.message}`, { routing_key: key, retry });
        ch.nack(msg, false, retry);
        eventsConsumed.inc({ routing_key: key, result: retry ? 'retry' : 'dropped' });
      }
    });
  });
  log.info(`[events] consuming ${queue} [${routingKeys.join(', ')}]`);
}

// True once connected. An unexpected close exits the process (see connect), so no stale state.
const isConnected = () => channel !== null;

// Graceful shutdown: close the channel (unacked messages go back to the queue), then the connection.
async function close() {
  const ch = channel;
  const conn = connection;
  channel = null;
  connection = null;
  if (ch) await ch.close();
  if (conn) await conn.close();
}

module.exports = { connect, publish, subscribe, isConnected, close };
