Name: im-api
Host: 0.0.0.0
Port: 18880
Mode: pro
Log:
  ServiceName: im-api
  Stat: false
  Mode: console
  Encoding: plain
  Level: info
Prometheus:
  Host: 0.0.0.0
  Port: 11010
  Path: /metrics
# 链路追踪：go-zero 的 Telemetry 块由 service.ServiceConf.SetUp() 自动拉起，
# 无需任何 interceptor 代码；Name 与顶层 Name 保持一致，保证服务可区分。
# 采样率参数化（OTEL_SAMPLER_ENTRY）：入口层是采样总量的主约束。
Telemetry:
  Name: im-api
  Endpoint: ${OTEL_ENDPOINT}
  Batcher: otlpgrpc
  Sampler: ${OTEL_SAMPLER_ENTRY}

Redis:
  Host: ${REDIS_ADDR}
  Pass: "${REDIS_PASSWORD}"

LocalCacheConf:
  Expire: 5m
  Limit: 1000
  Name: api-cache
  Topic: api-topic

Mongo:
  Uri: "${MONGO_URI}"
  Database: goim
  EnableCache: false

AuthRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: auth.rpc
  Stub: false
  EnableCache: false

UserRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: user.rpc
  Stub: false
  EnableCache: false

RelationRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: relation.rpc
  Stub: false
  EnableCache: false

MsgRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: msg.rpc
  Stub: false
  EnableCache: false

GroupRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: group.rpc
  Stub: false
  EnableCache: false

ConvRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: conversation.rpc
  Stub: false
  EnableCache: false

ThirdRpc:
  Etcd:
    Hosts:
      - ${ETCD_ADDR}
    Key: third.rpc
  Stub: false
  EnableCache: false
