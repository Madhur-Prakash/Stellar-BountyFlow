#!/usr/bin/env bash
# Idempotently creates BountyFlow topics and their dead-letter topics.
#
# Works with old and new kafka-topics.sh alike: older releases refuse --if-not-exists together with
# --bootstrap-server, so the existing topics are listed first and only the missing ones are created.
set -euo pipefail
BOOTSTRAP="${KAFKA_BOOTSTRAP:-kafka:9092}"
PREFIX="${KAFKA_TOPIC_PREFIX:-}"
KAFKA_TOPICS="${KAFKA_TOPICS_BIN:-/opt/kafka/bin/kafka-topics.sh}"
TOPICS=(bounty.events application.events submission.events payment.events notification.events analytics.events blockchain.events email.events)

existing="$("$KAFKA_TOPICS" --bootstrap-server "$BOOTSTRAP" --list)"

for t in "${TOPICS[@]}"; do
  for name in "${PREFIX}${t}" "${PREFIX}${t}.dlq"; do
    if grep -qxF "$name" <<<"$existing"; then
      echo "topic exists: $name"
      continue
    fi
    "$KAFKA_TOPICS" --bootstrap-server "$BOOTSTRAP" --create \
      --topic "$name" --partitions 3 --replication-factor 1 >/dev/null
    echo "topic created: $name"
  done
done
