#!/usr/bin/env bash
# Idempotently creates BountyFlow topics and their dead-letter topics.
#
# Works with old and new kafka-topics.sh alike: older releases refuse --if-not-exists together with
# --bootstrap-server, so the existing topics are listed first and only the missing ones are created.
set -euo pipefail
PREFIX="${KAFKA_TOPIC_PREFIX:-}"
KAFKA_TOPICS="${KAFKA_TOPICS_BIN:-/opt/kafka/bin/kafka-topics.sh}"
KAFKA_CONTAINER="${KAFKA_CONTAINER:-kafka}"

if [[ -x "$KAFKA_TOPICS" ]]; then
  kafka_topics() { "$KAFKA_TOPICS" "$@"; }
  DEFAULT_BOOTSTRAP="kafka:9092"
elif command -v docker >/dev/null 2>&1; then
  kafka_topics() { docker exec "$KAFKA_CONTAINER" "$KAFKA_TOPICS" "$@"; }
  DEFAULT_BOOTSTRAP="localhost:9092"
else
  echo "Kafka CLI not found at $KAFKA_TOPICS and Docker is unavailable." >&2
  exit 127
fi

BOOTSTRAP="${KAFKA_BOOTSTRAP:-$DEFAULT_BOOTSTRAP}"
TOPICS=(bounty.events application.events submission.events payment.events notification.events analytics.events blockchain.events email.events)

existing="$(kafka_topics --bootstrap-server "$BOOTSTRAP" --list)"

for t in "${TOPICS[@]}"; do
  for name in "${PREFIX}${t}" "${PREFIX}${t}.dlq"; do
    if grep -qxF "$name" <<<"$existing"; then
      echo "topic exists: $name"
      continue
    fi
    kafka_topics --bootstrap-server "$BOOTSTRAP" --create \
      --topic "$name" --partitions 3 --replication-factor 1 >/dev/null
    echo "topic created: $name"
  done
done
