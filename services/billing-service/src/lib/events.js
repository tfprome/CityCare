// RabbitMQ helper: one topic exchange ("hcm.events") shared by every service.
// Publishers emit domain events; each consumer owns a durable queue bound to the keys it cares about.
const amqp = require('amqplib');

const EXCHANGE = 'hcm.events';
let channel = null;

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function connect(url, retries = 30) {
  for (let attempt = 1; attempt <= retries; attempt++) {
    try {
      const conn = await amqp.connect(url);
      conn.on('close', () => {
        // Let the container orchestrator restart us with a clean connection.
        console.error('[events] RabbitMQ connection closed, exiting');
        process.exit(1);
      });
      channel = await conn.createChannel();
      await channel.assertExchange(EXCHANGE, 'topic', { durable: true });
      console.log('[events] connected to RabbitMQ');
      return channel;
    } catch (err) {
      console.log(`[events] RabbitMQ not ready (${attempt}/${retries}): ${err.message}`);
      await sleep(2000);
    }
  }
  throw new Error('Could not connect to RabbitMQ');
}

function publish(routingKey, data) {
  if (!channel) {
    console.error(`[events] cannot publish ${routingKey}: not connected`);
    return false;
  }
  const message = { event: routingKey, occurredAt: new Date().toISOString(), data };
  console.log(`[events] -> ${routingKey}`);
  return channel.publish(EXCHANGE, routingKey, Buffer.from(JSON.stringify(message)), {
    persistent: true,
    contentType: 'application/json',
  });
}

async function subscribe(queue, routingKeys, handler) {
  await channel.assertQueue(queue, { durable: true });
  for (const key of routingKeys) await channel.bindQueue(queue, EXCHANGE, key);
  await channel.prefetch(10);
  await channel.consume(queue, async (msg) => {
    if (!msg) return;
    const key = msg.fields.routingKey;
    try {
      const body = JSON.parse(msg.content.toString());
      console.log(`[events] <- ${key}`);
      await handler(body.data, key);
      channel.ack(msg);
    } catch (err) {
      console.error(`[events] handler failed for ${key}: ${err.message}`);
      // Retry once, then drop to avoid poison-message loops.
      channel.nack(msg, false, !msg.fields.redelivered);
    }
  });
  console.log(`[events] consuming ${queue} [${routingKeys.join(', ')}]`);
}

// True once connected. A closed connection exits the process (see connect), so no stale state.
const isConnected = () => channel !== null;

module.exports = { connect, publish, subscribe, isConnected };
