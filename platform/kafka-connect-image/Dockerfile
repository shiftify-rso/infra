# syntax=docker/dockerfile:1.7
# Strimzi Kafka Connect image with the Debezium PostgreSQL connector plugin.
# Keep STRIMZI_KAFKA_IMAGE in step with the Strimzi chart and the Kafka version in platform/kafka.
ARG STRIMZI_KAFKA_IMAGE=quay.io/strimzi/kafka:1.3.1-kafka-4.3.2
FROM ${STRIMZI_KAFKA_IMAGE}

ARG DEBEZIUM_VERSION=3.7.1.Final
# sha256 of debezium-connector-postgres-${DEBEZIUM_VERSION}-plugin.tar.gz (sha1 cross-checked against Maven Central)
ARG DEBEZIUM_SHA256=0b2ec2bb5b84dacf4501773aca754bba05c299ca2ae278985f1af260460af955

USER root:root
ADD --checksum=sha256:${DEBEZIUM_SHA256} \
    https://repo1.maven.org/maven2/io/debezium/debezium-connector-postgres/${DEBEZIUM_VERSION}/debezium-connector-postgres-${DEBEZIUM_VERSION}-plugin.tar.gz \
    /tmp/debezium-postgres.tar.gz
RUN mkdir -p /opt/kafka/plugins \
 && tar -xzf /tmp/debezium-postgres.tar.gz -C /opt/kafka/plugins \
 && rm /tmp/debezium-postgres.tar.gz
USER 1001
