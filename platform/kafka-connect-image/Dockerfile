# syntax=docker/dockerfile:1.7
# Strimzi Kafka Connect image with the Debezium PostgreSQL connector plugin.
# Keep STRIMZI_KAFKA_IMAGE in step with the Strimzi chart and the Kafka version in platform/kafka.
ARG STRIMZI_KAFKA_IMAGE=quay.io/strimzi/kafka:1.3.1-kafka-4.3.2
ARG CURL_IMAGE=curlimages/curl:8.23.0

# Download stage: Maven Central answers shared CI runners with 429 at times, so retry instead of ADD.
FROM ${CURL_IMAGE} AS plugin
ARG DEBEZIUM_VERSION=3.7.1.Final
# sha256 of debezium-connector-postgres-${DEBEZIUM_VERSION}-plugin.tar.gz (sha1 cross-checked against Maven Central)
ARG DEBEZIUM_SHA256=0b2ec2bb5b84dacf4501773aca754bba05c299ca2ae278985f1af260460af955
WORKDIR /tmp/plugin
RUN curl -fsSL --retry 8 --retry-all-errors --retry-delay 5 -o debezium-postgres.tar.gz \
      https://repo1.maven.org/maven2/io/debezium/debezium-connector-postgres/${DEBEZIUM_VERSION}/debezium-connector-postgres-${DEBEZIUM_VERSION}-plugin.tar.gz \
 && echo "${DEBEZIUM_SHA256}  debezium-postgres.tar.gz" | sha256sum -c - \
 && mkdir plugins \
 && tar -xzf debezium-postgres.tar.gz -C plugins

FROM ${STRIMZI_KAFKA_IMAGE}
COPY --from=plugin --chown=0:0 /tmp/plugin/plugins /opt/kafka/plugins
