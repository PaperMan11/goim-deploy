Name: im-push
Mode: pro
Log:
  ServiceName: im-push
  Stat: false
  Mode: console
  Encoding: plain
  Level: info
Prometheus:
  Host: 0.0.0.0
  Port: 11050
  Path: /metrics
# 链路追踪：Name 与顶层 Name 一致（全局唯一）；采样统一由 OTEL_SAMPLER_RPC 注入
Telemetry:
  Name: im-push
  Endpoint: ${OTEL_ENDPOINT}
  Batcher: otlpgrpc
  Sampler: ${OTEL_SAMPLER_RPC}

OfflinePushTopic:
  Brokers:
    - ${KAFKA_BROKERS}
  Topic: msg-offline-push-topic
  GroupID: msg-offline-push-group
  Offset: last
  MinBytes: 1024
  MaxBytes: 1048576
  Processors: 4
  Consumers: 2
  # 本块同时作为 msg-offline-push-topic 的生产者配置（攒批参数见 .env.example）
  BatchSize: ${KAFKA_PRODUCER_BATCH_SIZE}
  BatchTimeout: ${KAFKA_PRODUCER_BATCH_TIMEOUT}
  BatchBytes: ${KAFKA_PRODUCER_BATCH_BYTES}

PushConsumer:
  Brokers:
    - ${KAFKA_BROKERS}
  Topic: msg-push-topic
  GroupID: msg-push-group
  Offset: last
  MinBytes: 1
  MaxBytes: 1048576
  Processors: 4
  Consumers: 1
  KeySharding: true

Redis:
  Host: ${REDIS_ADDR}
  Pass: "${REDIS_PASSWORD}"

LocalCacheConf:
  Expire: 5m
  Limit: 1000
  Name: push-cache
  Topic: push-topic

Mongo:
  Uri: "${MONGO_URI}"
  Database: goim

UserRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: user.rpc
  Stub: false
  EnableCache: false

GatewayRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: msggateway.rpc
  Stub: false
  EnableCache: false

GroupRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: group.rpc
  Stub: false
  EnableCache: false
