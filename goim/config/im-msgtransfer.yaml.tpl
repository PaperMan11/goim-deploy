Name: im-msgtransfer
Mode: pro
Log:
  ServiceName: im-msgtransfer
  Stat: false
  Mode: console
  Encoding: plain
  Level: info
Prometheus:
  Host: 0.0.0.0
  Port: 11040
  Path: /metrics
# 链路追踪：Name 与顶层 Name 一致（全局唯一）；采样统一由 OTEL_SAMPLER_RPC 注入
Telemetry:
  Name: im-msgtransfer
  Endpoint: ${OTEL_ENDPOINT}
  Batcher: otlpgrpc
  Sampler: ${OTEL_SAMPLER_RPC}

MsgTransferConsumer:
  Brokers:
    - ${KAFKA_BROKERS}
  Topic: msg-transfer-topic
  GroupID: msg-transfer-group
  Offset: last
  MinBytes: 1
  MaxBytes: 1048576
  Processors: 4
  Consumers: 1
  KeySharding: true

MsgPersistentTopic:
  Brokers:
    - ${KAFKA_BROKERS}
  Topic: msg-persist-topic
  GroupID: msg-persist-group
  Offset: last
  MinBytes: 1
  MaxBytes: 1048576
  Processors: 4
  Consumers: 1
  # 本块同时作为 msg-persist-topic 的生产者配置：攒批窗口压到毫秒级，
  # 避免 kafka-go 默认 BatchTimeout=1s 把单条消息延迟拖到秒级
  BatchSize: ${KAFKA_PRODUCER_BATCH_SIZE}
  BatchTimeout: ${KAFKA_PRODUCER_BATCH_TIMEOUT}
  BatchBytes: ${KAFKA_PRODUCER_BATCH_BYTES}

MsgPushProducer:
  Brokers:
    - ${KAFKA_BROKERS}
  Topic: msg-push-topic
  GroupID: msg-push-group
  BatchSize: ${KAFKA_PRODUCER_BATCH_SIZE}
  BatchTimeout: ${KAFKA_PRODUCER_BATCH_TIMEOUT}
  BatchBytes: ${KAFKA_PRODUCER_BATCH_BYTES}

Redis:
  Host: ${REDIS_ADDR}
  Pass: "${REDIS_PASSWORD}"

LocalCacheConf:
  Expire: 5m
  Limit: 1000
  Name: msgtransfer-cache
  Topic: msgtransfer-topic

Mongo:
  Uri: "${MONGO_URI}"
  Database: goim

MsgRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: msg.rpc
  Stub: false
  EnableCache: false
